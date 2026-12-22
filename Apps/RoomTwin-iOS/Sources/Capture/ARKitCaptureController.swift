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
    public let kind: RoomOpeningKind
    public let label: String
    public var startWorld: SIMD3<Float>
    public var endWorld: SIMD3<Float>
    public var heightMeters: Float
    public var heightObserved: Bool

    public var widthMeters: Float {
        hypot(endWorld.x - startWorld.x, endWorld.z - startWorld.z)
    }
}

public struct ObjectReviewDraft: Sendable {
    public var snapshotId: String
    public var objectName: String
    public var rigidity: ObjectRigidity
    public var surfaceOpticalKind: SurfaceOpticalKind
    public var isReferenceItem: Bool
    public var addToMeasuredRoom: Bool
    public var trimTopCM: Double
    public var savedAssetId: String?
    public var savedSnapshotId: String?
    public var savedAddedToRoom: Bool
    public var savedName: String
    public var savedRigidity: ObjectRigidity
    public var savedOpticalKind: SurfaceOpticalKind
    public var savedIsReferenceItem: Bool
    public var savedTrimTopCM: Double
}

public struct CompletedObjectSnapshot: Sendable, Identifiable {
    public let id: String
    public let shape: FittedShapeState
    public let primitive: PrimitiveBoxState
    public let previewContourSegments: [(SIMD3<Float>, SIMD3<Float>)]
    public let realScannedMesh: RealScannedTriangleMesh
    public let realMeshVertexColors: [SIMD4<Float>]
    public let keyframeCount: Int
    public let sourceBundleId: String?
    public let surfaceOpticalKind: SurfaceOpticalKind
    public let bakedTextures: BakedObjectTextures

    public init(
        id: String = UUID().uuidString,
        shape: FittedShapeState,
        primitive: PrimitiveBoxState,
        previewContourSegments: [(SIMD3<Float>, SIMD3<Float>)],
        realScannedMesh: RealScannedTriangleMesh,
        realMeshVertexColors: [SIMD4<Float>],
        keyframeCount: Int,
        sourceBundleId: String?,
        surfaceOpticalKind: SurfaceOpticalKind,
        bakedTextures: BakedObjectTextures
    ) {
        self.id = id
        self.shape = shape
        self.primitive = primitive
        self.previewContourSegments = previewContourSegments
        self.realScannedMesh = realScannedMesh
        self.realMeshVertexColors = realMeshVertexColors
        self.keyframeCount = keyframeCount
        self.sourceBundleId = sourceBundleId
        self.surfaceOpticalKind = surfaceOpticalKind
        self.bakedTextures = bakedTextures
    }

    /// Returns a copy with top-clutter trim applied while keeping the object's base elevation fixed
    /// (shared across saving, room commit, AR placement, OBJ export, and USDZ export).
    public func applyingTopTrim(_ trimTopMeters: Double) -> CompletedObjectSnapshot {
        let clampedTrim = max(0.0, trimTopMeters)
        guard clampedTrim > 1e-6, shape.detectedKind != .planar else { return self }
        var trimmedPrim = primitive
        var trimmedShape = shape
        let newBoxH = max(0.04, primitive.heightMeters - clampedTrim)
        let actualDeltaH = primitive.heightMeters - newBoxH
        trimmedPrim.heightMeters = newBoxH
        trimmedPrim.centerY -= actualDeltaH * 0.5
        trimmedShape.boxState = trimmedPrim
        trimmedShape.centerY = trimmedPrim.centerY
        trimmedShape.heightMeters = newBoxH
        if trimmedShape.detectedKind == .cylinder {
            trimmedShape.cylinderHeightMeters = max(0.04, trimmedShape.cylinderHeightMeters - clampedTrim)
        }
        return CompletedObjectSnapshot(
            id: id,
            shape: trimmedShape,
            primitive: trimmedPrim,
            previewContourSegments: previewContourSegments,
            realScannedMesh: realScannedMesh,
            realMeshVertexColors: realMeshVertexColors,
            keyframeCount: keyframeCount,
            sourceBundleId: sourceBundleId,
            surfaceOpticalKind: surfaceOpticalKind,
            bakedTextures: bakedTextures
        )
    }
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
    private var hasExplicitPlacementTarget: Bool = false
    private var hasEstablishedRoomFloorFrame: Bool = false
    private var arFromRoomByRoomId: [String: Transform4DoF] = [:]
    private var establishedFloorFrameRoomIds: Set<String> = []
    private var preSessionInstanceIds: Set<String> = []
    private var disqualifiedTier1AnchorIds: Set<String> = []
    private var preSessionShellRoomIds: Set<String> = []
    private var currentSessionCreatedInstanceIds: Set<String> = []
    private var currentSessionPoseUpdatedInstanceIds: Set<String> = []
    private var preAlignmentOriginalPoses: [String: (x: Double, y: Double, z: Double, yaw: Double)] = [:]
    private var submapShadowForOriginalId: [String: String] = [:]
    private var relocalizationTargetBySubmapId: [String: String] = [:]
    private var fallbackSubmapIdBySourceRoomId: [String: String] = [:]
    private var pendingRelocalizationTargetRoomId: String? {
        relocalizationTargetBySubmapId[roomDocument.activeRoomId]
    }
    private func fallbackSubmapId(for sourceRoomId: String) -> String {
        let rootRoomId = relocalizationTargetBySubmapId[sourceRoomId] ?? sourceRoomId
        if let existing = fallbackSubmapIdBySourceRoomId[rootRoomId] {
            return existing
        }
        let id = "submap-\(sessionId.prefix(6))-\(fallbackSubmapIdBySourceRoomId.count + 1)"
        fallbackSubmapIdBySourceRoomId[rootRoomId] = id
        return id
    }
    private var currentSessionRigidAnchors: [String: SIMD3<Double>] = [:]
    private var tier2TargetFeatures: [(label: String, worldPoint: SIMD3<Double>)] = []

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
                if !hasExplicitPlacementTarget {
                    ensurePlacementAssetReady()
                }
                hasExplicitPlacementTarget = false
                lastStatusMessage = "AR 试放：将准星对准地面空位，点「放到此处」落位并检查碰撞"
            }
        }
    }

    // --- Full-Room Live Shell State (Concave/Orthogonal Polygon + 3-Mode Opening Marking) ---
    @Published public private(set) var liveRoomShellPreview: RoomShellOverlayPreview?
    @Published public var roomFootprintStyle: RoomFootprintStyle = .orthogonalPolygon {
        didSet {
            if appScanMode == .fullRoom {
                refreshLiveRoomShellEstimate()
            }
        }
    }
    @Published public var roomOpeningKind: RoomOpeningKind = .doorway
    @Published public var roomOpeningMarkMode: ScopingMode = .twoPoint {
        didSet {
            pendingOpeningPointsWorld.removeAll()
            openingBrushSamplesWorld.removeAll()
            isOpeningBrushActive = false
            refreshLiveRoomShellEstimate()
        }
    }
    @Published public private(set) var markedRoomOpenings: [RoomOpeningMarker] = []
    @Published public private(set) var pendingOpeningPointsWorld: [SIMD3<Float>] = []
    @Published public var isOpeningBrushActive: Bool = false
    private var openingBrushSamplesWorld: [SIMD3<Float>] = []

    // --- Interactive AR Placement State (works independently of active scan + 3 texture display styles!) ---
    @Published public var placementDisplayStyle: ARPlacementDisplayStyle = .translucentTextured
    @Published public var placementTargetName: String = "演示鞋柜"
    @Published public var placementWidthMeters: Double = 1.20
    @Published public var placementHeightMeters: Double = 1.05
    @Published public var placementDepthMeters: Double = 0.38
    @Published public var placementWidthStdMeters: Double = 0.012
    @Published public var placementHeightStdMeters: Double = 0.012
    @Published public var placementDepthObserved: Bool = true
    @Published public var placementHasUnboundedUnknownFace: Bool = false
    @Published public var placementDepthStdMeters: Double = 0.012
    @Published public var placementRigidity: ObjectRigidity = .articulated
    @Published public var placementOpticalKind: SurfaceOpticalKind = .standard
    @Published public var placementSwingMeters: Double = 0.42
    @Published public var placementShowSwing: Bool = true
    @Published public var isPlacementAnchored: Bool = false
    @Published public var placementBaseCenter: SIMD3<Float> = SIMD3<Float>(0, -0.5, -1.4)
    @Published public var placementYawRadians: Float = 0
    @Published public var placementPitchRadians: Float = 0
    @Published public var placementRollRadians: Float = 0
    @Published public var placementScaleFactor: Float = 1.0
    @Published public var placementDragVerticalMode: Bool = false
    @Published public var placement3AxisRotateMode: Bool = false
    /// When OFF (default), 2-finger pinch pushes/pulls object forward/back along camera ray (preserving 1:1 physical size!).
    /// When ON, 2-finger pinch uniformly scales the object size.
    @Published public var placementPinchScaleMode: Bool = false
    @Published public var placementContactMode: PlacementContactMode = .floorGravity
    @Published public var placementWallFace: PlacementWallFace = .backNegZ
    @Published public var placementFloorFace: PlacementFloorFace = .bottomNegY
    @Published public var placementWallMountHeightMeters: Double = 1.20
    @Published public private(set) var placementSupportLabel: String = "贴地重力 · 离地 0cm"
    @Published public private(set) var placementCollisionStatus: FitDecisionStatus = .pass
    @Published public private(set) var placementCollisionMessage: String = "对准空地查看实尺虚影"
    /// Preserved finished snapshot & editable metadata draft across Virtual 3D Preview <-> AR Placement / Face Retake!
    @Published public var suspendedReviewSnapshot: CompletedObjectSnapshot?
    public var suspendedReviewDraft: ObjectReviewDraft?
    private struct RemovedOpeningSignature {
        var id: String
        var kind: RoomOpeningKind
        var centerAR: SIMD3<Float>
        var baseYAR: Float
    }
    private struct RoomOpeningEditState {
        var marked: [RoomOpeningMarker] = []
        var cleared: Bool = false
        var removedSignatures: [RemovedOpeningSignature] = []
    }
    private var hasExplicitlyClearedRoomOpenings: Bool = false
    private var removedOpeningSignatures: [RemovedOpeningSignature] = []
    private var openingEditStateByRoomId: [String: RoomOpeningEditState] = [:]

    private func switchRoomOpeningEditState(from oldRoomId: String, to newRoomId: String) {
        guard oldRoomId != newRoomId else { return }
        openingEditStateByRoomId[oldRoomId] = RoomOpeningEditState(
            marked: markedRoomOpenings,
            cleared: hasExplicitlyClearedRoomOpenings,
            removedSignatures: removedOpeningSignatures
        )
        let incoming = openingEditStateByRoomId[newRoomId] ?? RoomOpeningEditState()
        markedRoomOpenings = incoming.marked
        hasExplicitlyClearedRoomOpenings = incoming.cleared
        removedOpeningSignatures = incoming.removedSignatures
        pendingOpeningPointsWorld.removeAll()
        openingBrushSamplesWorld.removeAll()
        isOpeningBrushActive = false
    }
    /// Active single-face direct photo retake mode (launched from 3D Preview tap on any face).
    @Published public var faceRetakeTarget: PrimitiveFace?
    private var faceRetakeSnapshot: CompletedObjectSnapshot?
    private var placementBakedTextures: BakedObjectTextures?
    private var placementMetalTextures: [PrimitiveFace: MTLTexture] = [:]
    private var placementTextureVersion: Int = 0
    private var uploadedPlacementTextureVersion: Int = -1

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
    private var pendingChangeCandidateInstance: RoomObjectInstance?
    private var activeOpticalPointPredicate: ((SIMD3<Double>) -> Bool)?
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
    private var currentDepthMap: CVPixelBuffer?
    private var latestCameraTransform: simd_float4x4 = matrix_identity_float4x4
    private var latestCameraIntrinsics: simd_float3x3 = matrix_identity_float3x3
    private var latestPortraitViewMatrix: simd_float4x4 = matrix_identity_float4x4
    /// Angularly bucketed multi-view RGB+Depth keyframes (12 azimuth x 3 aim-pitch bins = 36 slots)
    /// PLUS up to 10 un-evictable manual/auto captures so tilting from top to front/side NEVER drops a view!
    private var textureKeyframesByBin: [Int: CameraTextureKeyframe] = [:]
    private var manualTextureKeyframes: [CameraTextureKeyframe] = []
    private var textureKeyframes: [CameraTextureKeyframe] {
        Array(textureKeyframesByBin.values) + manualTextureKeyframes
    }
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
    private var active2DCutPredicate: ((SIMD3<Double>) -> Bool)?
    private var rulerFirstEndpointWorld: SIMD3<Double>?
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
        self.preSessionInstanceIds = Set(
            self.roomDocument.measuredInstances.map(\.id)
                + self.roomDocument.designLayouts.flatMap { $0.instances.map(\.id) }
        )
        self.preSessionShellRoomIds = Set(
            self.roomDocument.rooms
                .filter { !$0.footprintPolygon.isEmpty || !$0.openings.isEmpty }
                .map(\.id)
        )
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
        let updatedPrim = geometryEngine.activePrimitiveState()
        activePrimitive = updatedPrim
        syncActiveShape(
            with: updatedPrim, overrideWidthStd: report.widthStdMeters, overrideHeightStd: report.heightStdMeters,
            overrideDepthStd: report.depthStdMeters)
        convergenceBanner = String(
            format: "FP64 收敛(%d次) · 尺度×%.4f · W±%.1fmm",
            report.iterations, report.estimatedScale, report.widthStdMeters * 1000.0
        )
        lastStatusMessage = "FP64 Factor Graph 精算与协方差更新完成"
    }

    /// Keeps `activeShape` (HUD readout, planar/cylinder overlays, and completed snapshot) strictly synchronized
    /// whenever `activePrimitive` is modified by ruler calibration, manual dimension, face hypothesis, trim, 4-DoF shift, or FP64 refine!
    private func syncActiveShape(
        with prim: PrimitiveBoxState,
        overrideWidthStd: Double? = nil,
        overrideHeightStd: Double? = nil,
        overrideDepthStd: Double? = nil
    ) {
        guard var shape = activeShape, shape.initialized, prim.initialized else { return }
        let oldBox = shape.boxState
        let oldYaw = oldBox.yawRadians
        shape.boxState = prim
        // Note: wait until after switch .planar before overwriting shape.centerX/Y/Z so planar reads oldPlanarCenter cleanly!
        let priorCenterX = shape.centerX
        let priorCenterY = shape.centerY
        let priorCenterZ = shape.centerZ
        shape.centerX = prim.centerWorld.x
        shape.centerY = prim.centerWorld.y
        shape.centerZ = prim.centerWorld.z
        shape.yawRadians = prim.yawRadians
        shape.hasUnboundedUnknownFace = prim.hasUnboundedUnknownFace

        shape.widthMeters = prim.widthMeters
        shape.heightMeters = prim.heightMeters
        shape.widthStdMeters = overrideWidthStd ?? prim.widthStdMeters
        shape.heightStdMeters = overrideHeightStd ?? prim.heightStdMeters
        if shape.detectedKind != .planar, prim.faces.count >= 6 {
            let isHoriz = abs(shape.planeNormalY) >= 0.5
            let missingMeasured =
                isHoriz
                ? (prim.faces[2].observability == .userMeasured || prim.faces[3].observability == .userMeasured)
                : (prim.faces[4].observability == .userMeasured || prim.faces[5].observability == .userMeasured)
            if missingMeasured {
                shape.depthObserved = true
            }
        }
        if shape.depthObserved {
            shape.depthMeters = prim.depthMeters
            shape.depthStdMeters = overrideDepthStd ?? prim.depthStdMeters
        }

        switch shape.detectedKind {
        case .planar:
            let oldPlanarCenter = SIMD3<Double>(priorCenterX, priorCenterY, priorCenterZ)
            let dYaw = Float(prim.yawRadians - oldYaw)
            if abs(dYaw) > 1e-5 {
                let qY = simd_quatf(angle: dYaw, axis: SIMD3<Float>(0, 1, 0))
                let rotU = simd_normalize(qY.act(shape.planeAxisUWorld))
                let rotV = simd_normalize(qY.act(shape.planeAxisVWorld))
                let rotN = simd_normalize(qY.act(shape.planeNormalWorld))
                shape.planeAxisUX = Double(rotU.x)
                shape.planeAxisUY = Double(rotU.y)
                shape.planeAxisUZ = Double(rotU.z)
                shape.planeAxisVX = Double(rotV.x)
                shape.planeAxisVY = Double(rotV.y)
                shape.planeAxisVZ = Double(rotV.z)
                shape.planeNormalX = Double(rotN.x)
                shape.planeNormalY = Double(rotN.y)
                shape.planeNormalZ = Double(rotN.z)
            }
            let isHorizontal = abs(shape.planeNormalY) >= 0.5
            let oldBoxW = max(1e-4, oldBox.widthMeters)
            let oldBoxH = max(1e-4, isHorizontal ? oldBox.depthMeters : oldBox.heightMeters)
            let newBoxH = isHorizontal ? prim.depthMeters : prim.heightMeters
            let wRatio = prim.widthMeters / oldBoxW
            let hRatio = newBoxH / oldBoxH
            // If dimensions changed (trim / hypothesis edit on a tilted plane), map the center shift along
            // the intrinsic (planeU, planeV) basis so the rectangle stays strictly on the measured surface!
            let dBoxWorld = prim.centerWorld - oldBox.centerWorld
            if (abs(wRatio - 1.0) > 1e-5 || abs(hRatio - 1.0) > 1e-5) && simd_length(dBoxWorld) > 1e-6 {
                let pYaw = prim.yawRadians
                let wLocalX = SIMD3<Double>(cos(pYaw), 0, -sin(pYaw))
                let wLocalH = isHorizontal ? SIMD3<Double>(sin(pYaw), 0, cos(pYaw)) : SIMD3<Double>(0, 1, 0)
                let planeU = SIMD3<Double>(shape.planeAxisUX, shape.planeAxisUY, shape.planeAxisUZ)
                let planeV = SIMD3<Double>(shape.planeAxisVX, shape.planeAxisVY, shape.planeAxisVZ)
                let dLocX = simd_dot(dBoxWorld, wLocalX)
                let dLocH = simd_dot(dBoxWorld, wLocalH)
                let signU: Double = simd_dot(planeU, wLocalX) >= 0 ? 1.0 : -1.0
                let signV: Double = simd_dot(planeV, wLocalH) >= 0 ? 1.0 : -1.0
                let dU = signU * dLocX * (shape.planeWidthMeters / oldBoxW)
                let dV = signV * dLocH * (shape.planeHeightMeters / oldBoxH)
                let shifted = oldPlanarCenter + planeU * dU + planeV * dV
                shape.centerX = shifted.x
                shape.centerY = shifted.y
                shape.centerZ = shifted.z
            } else {
                // Pure 4-DoF translation/rotation without trim: apply exact world delta.
                let shifted = oldPlanarCenter + dBoxWorld
                shape.centerX = shifted.x
                shape.centerY = shifted.y
                shape.centerZ = shifted.z
            }
            // Preserve intrinsic in-plane dimensions for tilted planes while propagating trims, scaling, and manual overrides.
            shape.planeWidthMeters = max(0.01, shape.planeWidthMeters * wRatio)
            shape.planeHeightMeters = max(0.01, shape.planeHeightMeters * hRatio)
            shape.planeWidthStdMeters = overrideWidthStd ?? prim.widthStdMeters
            shape.planeHeightStdMeters =
                isHorizontal ? (overrideDepthStd ?? prim.depthStdMeters) : (overrideHeightStd ?? prim.heightStdMeters)
            shape.widthMeters = shape.planeWidthMeters
            shape.heightMeters = shape.planeHeightMeters
            shape.widthStdMeters = shape.planeWidthStdMeters
            shape.heightStdMeters = shape.planeHeightStdMeters
        case .cylinder:
            let diam = prim.widthMeters
            let diamStd = overrideWidthStd ?? prim.widthStdMeters
            shape.cylinderRadiusMeters = max(0.01, 0.5 * diam)
            shape.cylinderRadiusStdMeters = max(0.0005, 0.5 * diamStd)
            shape.cylinderHeightMeters = prim.heightMeters
            shape.cylinderHeightStdMeters = overrideHeightStd ?? prim.heightStdMeters
            shape.widthMeters = diam
            shape.depthMeters = diam
            shape.widthStdMeters = diamStd
            shape.depthStdMeters = diamStd
        case .box, .freeform, .auto:
            break
        }
        activeShape = shape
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

    private var selectionGeneration: Int = 0
    private var libraryFitPlacementCenter: SIMD3<Double>?
    private var libraryFitPlacementYaw: Double?

    public func clearCurrentSelection() {
        selectionGeneration &+= 1
        meshManager.clearPaintSelection()
        markedCornersWorld.removeAll()
        clear2DCutLine()
        activeOpticalPointPredicate = nil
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

    /// Resets the current object scan completely, rotates to a fresh evidence bundle, and returns to Step 1 for the next object.
    public func resetActiveObject() {
        if capturedCount > 0 {
            _ = ensureBundleCommitted()
        }
        writer = nil
        activeBundleURL = nil
        sessionId = UUID().uuidString
        currentEpochIndex = 1

        completedSnapshot = nil
        suspendedReviewSnapshot = nil
        suspendedReviewDraft = nil
        selectedAssetForFitId = nil
        libraryFitPlacementCenter = nil
        libraryFitPlacementYaw = nil
        showVirtualSlotOverlay = false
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
        textureKeyframesByBin.removeAll()
        manualTextureKeyframes.removeAll()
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
        meshManager.beginNewPaintStroke(isErase: isBrushEraserMode)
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
            clearCurrentSelection()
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
            clearCurrentSelection()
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
            if activeShape?.initialized == true {
                lastStatusMessage = "已完成 \(maxCorners) 点框定 — 可进入下一步精校"
            } else {
                lastStatusMessage = "框选区域深度点不足，请稍靠近表面后重新标记角点"
            }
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
        let cutPred = active2DCutPredicate
        let opticalPred = activeOpticalPointPredicate
        let combinedMeshPredicate: ((SIMD3<Double>) -> Bool)?
        if let cutPred, let opticalPred {
            combinedMeshPredicate = { pt in cutPred(pt) && opticalPred(pt) }
        } else {
            combinedMeshPredicate = cutPred ?? opticalPred
        }
        let contours = meshManager.extractSelectedObjectPreviewContours(
            corners: markedCornersWorld,
            useBrushSelection: scopingMode == .brush,
            centerWorld: centerF,
            cutPredicate: combinedMeshPredicate
        )
        let camPosD = currentCameraWorldPosition()
        let camPosF = SIMD3<Float>(Float(camPosD.x), Float(camPosD.y), Float(camPosD.z))
        let realMesh = meshManager.extractSelectedObjectTriangleMesh(
            corners: markedCornersWorld,
            useBrushSelection: scopingMode == .brush,
            centerWorld: centerF,
            yawRadians: Float(prim.yawRadians),
            cameraWorldPos: camPosF,
            requestedKind: requestedShapeKind,
            cutPredicate: combinedMeshPredicate
        )
        // Capture current live camera frame into the angular keyframe pool right before baking
        captureTextureKeyframeNow(force: true)
        let kfs = textureKeyframes
        let baked = SurfaceTextureBaker.bakeTextures(
            shape: shape,
            primitive: prim,
            opticalKind: activeOpticalKind,
            keyframes: kfs
        )
        let meshColors = SurfaceTextureBaker.bakeRealMeshVertexColors(mesh: realMesh, keyframes: kfs)
        completedSnapshot = CompletedObjectSnapshot(
            shape: shape,
            primitive: prim,
            previewContourSegments: contours,
            realScannedMesh: realMesh,
            realMeshVertexColors: meshColors,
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
            let excludeBgWall = (requestedShapeKind != .planar) && !activeOpticalKind.rejectsInteriorDepth
            points = meshManager.collectBrushPaintedPoints(excludeBackgroundWallAndFloor: excludeBgWall)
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
        // Reapply any persisted 2D screen cut constraint unconditionally so incoming ARMeshAnchor updates
        // or brush edits never silently fall back to the unfiltered selection!
        if let cutPred = active2DCutPredicate {
            points = points.filter(cutPred)
        }

        guard points.count >= 8 else {
            if scopingMode == .brush && paintedSurfaceCount == 0 {
                // User erased the entire brush selection: invalidate fitted shape/primitive & reset engine constraints!
                activeOpticalPointPredicate = nil
                geometryEngine.resetActivePrimitive()
                activePrimitive = nil
                activeShape = nil
                selectedSeedWorldPos = nil
                selectedSeedWorldNormal = nil
                liveSampledWorldPoints.removeAll()
                latestROIPointsDouble.removeAll()
                convergenceBanner = nil
                lastStatusMessage = "已清空选区 — 按住按钮涂抹目标表面"
            } else if scopingMode == .brush && paintedSurfaceCount > 0 {
                lastStatusMessage = "继续移动手机扫出更多表面并涂抹..."
            }
            return
        }

        let seedF = selectedSeedWorldPos ?? SIMD3<Float>(Float(points[0].x), Float(points[0].y), Float(points[0].z))
        let normalF = selectedSeedWorldNormal ?? SIMD3<Float>(0, 0, 1)
        let seedD = SIMD3<Double>(Double(seedF.x), Double(seedF.y), Double(seedF.z))
        let normalD = SIMD3<Double>(Double(normalF.x), Double(normalF.y), Double(normalF.z))

        // Reject phantom behind-mirror / through-window LiDAR depth points when marked as Mirror or Glass Window,
        // and persist the exact same front-plane predicate so real-mesh preview & USDZ export apply identical filtering!
        let opticalPredicate = OpticalSurfacePointFilter.makeFrontPlanePredicate(
            from: points,
            seedWorldPos: seedD,
            seedNormalWorld: normalD,
            opticalKind: activeOpticalKind,
            cameraWorldPos: camPos
        )
        activeOpticalPointPredicate = opticalPredicate
        let cleanPoints = opticalPredicate.map { points.filter($0) } ?? points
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
        syncActiveShape(with: updated)
        lastStatusMessage = "\(face.displayName) → \(hypothesis.displayName)"
    }

    public func trimFace(_ face: PrimitiveFace, deltaMM: Double) {
        let updated = geometryEngine.trimFace(face, deltaMeters: deltaMM / 1000.0)
        activePrimitive = updated
        syncActiveShape(with: updated)
        lastStatusMessage = String(format: "Trimmed %@ by %+.0fmm", face.displayName, deltaMM)
    }

    public func applyManualDimension(axis: Int, measuredMM: Double, stdMM: Double = 1.0) {
        let prev = activePrimitive
        let stdM = max(0.2, stdMM) / 1000.0
        var updated = geometryEngine.applyManualDimension(
            axis: axis,
            measuredMeters: measuredMM / 1000.0,
            instrumentStdMeters: stdM
        )
        // For cylinders, X (width) and Z (depth) are coupled diameter axes — keep both synchronized!
        if activeShape?.detectedKind == .cylinder && (axis == 0 || axis == 2) {
            let coupledAxis = (axis == 0) ? 2 : 0
            updated = geometryEngine.applyManualDimension(
                axis: coupledAxis,
                measuredMeters: measuredMM / 1000.0,
                instrumentStdMeters: stdM
            )
        }
        activePrimitive = updated
        syncActiveShape(with: updated)
        let label = axis == 0 ? "W" : (axis == 1 ? "H" : "D")
        if let prev {
            let oldStd = (axis == 0 ? prev.widthStdMeters : (axis == 1 ? prev.heightStdMeters : prev.depthStdMeters)) * 1000.0
            let newStd = (axis == 0 ? updated.widthStdMeters : (axis == 1 ? updated.heightStdMeters : updated.depthStdMeters)) * 1000.0
            convergenceBanner = String(format: "Ruler %@=%.0fmm · σ %.1f → %.1fmm", label, measuredMM, oldStd, newStd)
        }
        lastStatusMessage = "Applied manual ruler constraint (\(label))"
    }

    /// Saves a scanned object (explicit reviewed snapshot primitive or live activePrimitive) into the personal library.
    /// Pass an existing `assetId` to update that saved record in place instead of creating a duplicate.
    @discardableResult
    public func saveActiveObjectToLibrary(
        assetId: String? = nil,
        name: String,
        rigidity: ObjectRigidity,
        isReference: Bool,
        swingMM: Double = 0,
        opticalKind: SurfaceOpticalKind? = nil,
        bakedTextures: BakedObjectTextures? = nil,
        overridePrimitive: PrimitiveBoxState? = nil,
        overrideShape: FittedShapeState? = nil
    ) -> Bool {
        guard let prim = overridePrimitive ?? activePrimitive, prim.initialized else {
            lastStatusMessage = "Scan or initialize an object first"
            return false
        }
        let shapeToPersist = overrideShape ?? activeShape
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = cleanName.isEmpty ? "Object #\(libraryAssets.count + 1)" : cleanName
        let resolvedId = assetId ?? UUID().uuidString
        let existingCreatedUTC = libraryAssets.first(where: { $0.id == resolvedId })?.createdUTC
        let nowUTC = ISO8601DateFormatter().string(from: Date())
        let asset = PersonalObjectAsset(
            id: resolvedId,
            name: finalName,
            category: isReference ? "reference" : "furniture",
            rigidity: rigidity,
            surfaceOpticalKind: opticalKind ?? activeOpticalKind,
            isReferenceItem: isReference,
            primitive: prim,
            fittedShape: shapeToPersist,
            articulatedSwingMeters: max(0, swingMM) / 1000.0,
            sourceBundleId: activeBundleURL?.deletingPathExtension().lastPathComponent,
            createdUTC: existingCreatedUTC ?? nowUTC,
            updatedUTC: nowUTC
        )
        do {
            libraryAssets = try assetStore.upsert(asset)
            if let tex = bakedTextures ?? completedSnapshot?.bakedTextures {
                SurfaceTextureBaker.saveAssetTextures(assetId: asset.id, textures: tex)
            }
            selectedAssetForFitId = asset.id
            lastStatusMessage = "Saved '\(finalName)' to Personal Library"
            return true
        } catch {
            lastStatusMessage = "Library save error: \(error.localizedDescription)"
            return false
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
        rulerFirstEndpointWorld = nil
        rulerEndpointsWorld = nil
        latestRulerSolution = nil
    }

    /// Handles a normalized screen tap (0..1, 0..1) in Ruler Calibration mode:
    /// unprojects each endpoint IMMEDIATELY on its own tap frame so camera motion between tap A and tap B cannot corrupt A!
    public func handleRulerScreenTap(normalizedPoint: CGPoint) {
        guard let tool = selectedCalibrationTool else { return }
        if rulerTapScreenPoints.count >= 2 {
            clearRulerMeasurement()
        }

        guard let worldPt = unprojectNormalizedScreenPoint(normalizedPoint, allowFallbackDepth: false) else {
            lastStatusMessage = "未检测到真实深度表面 — 请靠近标尺重新点选端点"
            return
        }
        rulerTapScreenPoints.append(normalizedPoint)

        if rulerTapScreenPoints.count == 1 {
            rulerFirstEndpointWorld = worldPt
            lastStatusMessage = "Ruler point A set — tap opposite end of \(tool.name)"
            return
        }

        guard let pA = rulerFirstEndpointWorld else {
            clearRulerMeasurement()
            return
        }
        let pB = worldPt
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
        syncActiveShape(with: updated)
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
        let predicate: (SIMD3<Double>) -> Bool = { wp in
            let clip = vp * SIMD4<Float>(Float(wp.x), Float(wp.y), Float(wp.z), 1.0)
            guard clip.w > 0.001 else { return false }
            let nx = Double((clip.x / clip.w) * 0.5 + 0.5)
            let ny = Double(0.5 - (clip.y / clip.w) * 0.5)
            let side = dx * (ny - Double(startNormalized.y)) - dy * (nx - Double(startNormalized.x))
            return side * keepSign >= 0
        }
        let filtered = latestROIPointsDouble.filter(predicate)

        guard filtered.count >= 16 else {
            lastStatusMessage = "2D cut left too few points — draw closer to object edge"
            return
        }
        active2DCutPredicate = predicate
        latestROIPointsDouble = filtered
        liveSampledWorldPoints = filtered.map { SIMD3<Float>(Float($0.x), Float($0.y), Float($0.z)) }
        // Refit through the multi-shape path so planar unknown-face constraints and manual refinements stay intact!
        refitSelectedSurfaceFromLiveMesh()
        lastStatusMessage = "2D Cut applied — kept \(filtered.count) object points"
    }

    public func clear2DCutLine() {
        cutLineNormalized = nil
        active2DCutPredicate = nil
        lastStatusMessage = "2D Cut cleared"
    }

    /// 4-DoF Translucent Overlay Manual Relocalization (X/Z/Y/Yaw with gravity locked).
    public func shift4DoF(dxMM: Double = 0, dyMM: Double = 0, dzMM: Double = 0, dYawDeg: Double = 0) {
        if showVirtualSlotOverlay, selectedAssetForFitId != nil {
            let baseCenter = libraryFitPlacementCenter ?? defaultCurrentSessionPlacement(forHeightMeters: 0.6).center
            let baseYaw = libraryFitPlacementYaw ?? defaultCurrentSessionPlacement(forHeightMeters: 0.6).yaw
            libraryFitPlacementCenter = baseCenter + SIMD3<Double>(dxMM / 1000.0, dyMM / 1000.0, dzMM / 1000.0)
            libraryFitPlacementYaw = baseYaw + dYawDeg * .pi / 180.0
            lastStatusMessage = String(format: "AR 试放定位 (ΔX%+.0f ΔZ%+.0f ΔY%+.0fmm, ΔYaw%+.0f°)", dxMM, dzMM, dyMM, dYawDeg)
            return
        }
        let updated = geometryEngine.shiftPrimitive4DoF(
            deltaWorld: SIMD3<Double>(dxMM / 1000.0, dyMM / 1000.0, dzMM / 1000.0),
            deltaYawRadians: dYawDeg * .pi / 180.0
        )
        activePrimitive = updated
        syncActiveShape(with: updated)
        lastStatusMessage = String(format: "4-DoF Align (ΔX%+.0f ΔZ%+.0f ΔY%+.0fmm, ΔYaw%+.0f°)", dxMM, dzMM, dyMM, dYawDeg)
    }

    public func snapRefineAfterRelocalize() {
        guard !latestROIPointsDouble.isEmpty else {
            lastStatusMessage = "No live ROI points to snap-refine"
            return
        }
        let snapped = geometryEngine.ingestDepthPoints(
            latestROIPointsDouble,
            cameraWorldPos: currentCameraWorldPosition(),
            depthNoiseMeters: 0.014
        )
        activePrimitive = snapped
        syncActiveShape(with: snapped)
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

    private func unprojectNormalizedScreenPoint(_ norm: CGPoint, allowFallbackDepth: Bool = true) -> SIMD3<Double>? {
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

        // Reject taps lacking real measured depth/surface geometry when strict metrology is requested (e.g. Ruler Calibration)!
        guard allowFallbackDepth else { return nil }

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

    /// Evaluates the 4-state virtual slot fit explicitly against a given primitive (used by Step 3 review sheet).
    public func evaluateSlotFit(
        for primitive: PrimitiveBoxState,
        targetName: String,
        slotWidthMMOverride: Double? = nil
    ) -> (targetName: String, objectWidthMM: Double, objectStdMM: Double, result: FitAssessmentResult)? {
        guard primitive.initialized else { return nil }
        let effectiveSlotWidthMM = slotWidthMMOverride ?? slotWidthMM
        let slotStdM = max(0.0005, slotStdMM / 1000.0)
        let objStdM = max(0.0005, primitive.widthStdMeters)
        let cov = sharedScaleCorrelation ? (0.65 * slotStdM * objStdM) : 0.0
        let res = geometryEngine.evaluateClearance1D(
            slotWidthMeters: effectiveSlotWidthMM / 1000.0,
            slotStdMeters: slotStdM,
            objectWidthMeters: primitive.widthMeters,
            objectStdMeters: objStdM,
            covarianceMetersSq: cov,
            requiredMarginMeters: requiredMarginMM / 1000.0,
            hasUnboundedUnknownSurface: primitive.hasUnboundedUnknownFace,
            passThresholdProbability: 0.99
        )
        return (targetName, primitive.widthMeters * 1000.0, objStdM * 1000.0, res)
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
        guard let prim = targetPrimitive else { return nil }
        return evaluateSlotFit(for: prim, targetName: targetName)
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
        let capturedSelectionGen = self.selectionGeneration

        Task { @MainActor [weak self] in
            let result = await ARSessionAsyncHelper.captureHighResolutionFrame(sessionBox: sessionBox)
            guard let self else { return }
            let camPos = SIMD3<Double>(
                Double(self.latestCameraTransform.columns.3.x),
                Double(self.latestCameraTransform.columns.3.y),
                Double(self.latestCameraTransform.columns.3.z)
            )
            guard self.sessionId == capturedSessionId,
                self.currentEpochIndex == capturedEpochIndex,
                self.selectionGeneration == capturedSelectionGen
            else {
                self.autoCaptureSM.markCaptureFinished(
                    accepted: false, cameraPos: camPos, viewDir: SIMD3(0, 0, 1), timestamp: CACurrentMediaTime())
                self.lastStatusMessage = "Discarded stale frame across epoch/selection change"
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

            // Always record this high-res / manual capture viewpoint in the angular texture keyframe pool!
            self.captureTextureKeyframeNow(force: true)
            // Refresh the multi-shape fit from the latest live growing LiDAR surface mesh (Plane / Cylinder / Box / Freeform).
            if !self.is4DoFAlignMode {
                let fCam = SIMD3<Double>(
                    Double(chosenFrame.camera.transform.columns.3.x),
                    Double(chosenFrame.camera.transform.columns.3.y),
                    Double(chosenFrame.camera.transform.columns.3.z)
                )
                self.refitSelectedSurfaceFromLiveMesh(cameraOverride: fCam)
            }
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
        let centerAR = snapshot.primitive.centerWorld
        let baseAR = SIMD3<Double>(centerAR.x, centerAR.y - snapshot.primitive.heightMeters * 0.5, centerAR.z)
        let activeRoomId = roomDocument.activeRoomId
        ensureRoomFloorFrameEstablished(nearARBase: baseAR)
        let roomFromAR = arFromRoomTransform.inverted()
        let baseRoom = roomFromAR.apply(to: baseAR)
        let centerRoom = baseRoom
        let floorY = max(0.0, baseRoom.y)
        let yawRoom = snapshot.primitive.yawRadians + roomFromAR.yawRadians
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "物体" : name

        let resolvedOptical = opticalKind ?? snapshot.surfaceOpticalKind
        let isHorizPlanar = snapshot.shape.detectedKind == .planar && abs(snapshot.shape.planeNormalY) >= 0.5
        // For horizontal planes (tabletops), primitive.depthMeters is a measured horizontal footprint axis
        // while thickness is along Y; only substitute placeholder depth for vertical single-surface scans!
        let resolvedDepth =
            (snapshot.shape.depthObserved || isHorizPlanar) ? snapshot.primitive.depthMeters : 0.04

        // If this exact snapshot was already added to the measured room (e.g. re-saving after metadata edits),
        // update the existing instance in place instead of creating a duplicate!
        if let sameIdx = roomDocument.measuredInstances.firstIndex(where: {
            $0.roomId == activeRoomId && $0.assetId == snapshot.id
        }) {
            var inst = roomDocument.measuredInstances[sameIdx]
            inst.name = cleanName
            inst.rigidity = rigidity
            inst.surfaceOpticalKind = resolvedOptical
            inst.xMeters = centerRoom.x
            inst.yMeters = floorY
            inst.zMeters = centerRoom.z
            inst.yawRadians = yawRoom
            inst.widthMeters = snapshot.primitive.widthMeters
            inst.heightMeters = snapshot.primitive.heightMeters
            inst.depthMeters = resolvedDepth
            inst.widthStdMeters = snapshot.primitive.widthStdMeters
            inst.heightStdMeters = snapshot.primitive.heightStdMeters
            inst.depthStdMeters = snapshot.primitive.depthStdMeters
            inst.depthObserved = snapshot.shape.depthObserved
            inst.hasUnboundedUnknownFace = snapshot.primitive.hasUnboundedUnknownFace
            inst.swingClearanceMeters = rigidity == .articulated ? 0.45 : 0.0
            inst.swingOpenEnabled = rigidity == .articulated
            inst.lastObservedEpochId = "epoch-\(currentEpochIndex)"
            roomDocument.measuredInstances[sameIdx] = inst
            if preSessionInstanceIds.contains(inst.id),
                !disqualifiedTier1AnchorIds.contains(inst.id),
                rigidity == .static,
                !resolvedOptical.rejectsInteriorDepth
            {
                currentSessionRigidAnchors[inst.id] = SIMD3<Double>(
                    centerAR.x, centerAR.y - snapshot.primitive.heightMeters * 0.5, centerAR.z)
            } else {
                currentSessionRigidAnchors.removeValue(forKey: inst.id)
            }
            saveRoomDocument()
            lastStatusMessage = "已更新房间实测中的「\(cleanName)」（无重复副本）"
            return
        }

        let candidateInst = RoomObjectInstance(
            assetId: snapshot.id,
            name: cleanName,
            roomId: activeRoomId,
            rigidity: rigidity,
            surfaceOpticalKind: resolvedOptical,
            xMeters: centerRoom.x,
            yMeters: floorY,
            zMeters: centerRoom.z,
            yawRadians: yawRoom,
            widthMeters: snapshot.primitive.widthMeters,
            heightMeters: snapshot.primitive.heightMeters,
            depthMeters: resolvedDepth,
            widthStdMeters: snapshot.primitive.widthStdMeters,
            heightStdMeters: snapshot.primitive.heightStdMeters,
            depthStdMeters: snapshot.primitive.depthStdMeters,
            depthObserved: snapshot.shape.depthObserved,
            hasUnboundedUnknownFace: snapshot.primitive.hasUnboundedUnknownFace,
            swingClearanceMeters: rigidity == .articulated ? 0.45 : 0.0,
            swingOpenEnabled: rigidity == .articulated,
            focusLOD: .lod1RoomContext,
            lastObservedEpochId: "epoch-\(currentEpochIndex)"
        )

        // Check if this physically overlaps an existing saved measured object (or explicitly matches its name
        // within 35 cm). Physically disjoint distinct objects (e.g. two 20 cm items 30 cm apart) NEVER collide
        // into the rescan branch unless explicitly sharing identity; and when change detection triggers,
        // the user can always pick "作为新物体添加" to keep both objects!
        let normalizedNewName = cleanName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let existingIdx = roomDocument.measuredInstances.firstIndex(where: { item in
            guard item.roomId == activeRoomId,
                abs(item.yMeters - floorY) < 0.25,
                abs(item.widthMeters - snapshot.primitive.widthMeters) < 0.15,
                abs(item.depthMeters - resolvedDepth) < 0.15
            else { return false }
            let distXZ = hypot(item.xMeters - centerRoom.x, item.zMeters - centerRoom.z)
            guard distXZ < 0.35 else { return false }
            let sameExplicitName =
                !normalizedNewName.isEmpty
                && item.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normalizedNewName
            let overlapReach =
                0.5 * (max(item.widthMeters, item.depthMeters) + max(snapshot.primitive.widthMeters, resolvedDepth))
            return sameExplicitName || distXZ < overlapReach
        }) {
            let existing = roomDocument.measuredInstances[existingIdx]
            if let change = ChangeDetectionEngine.detectChange(
                previous: existing,
                newPositionWorld: SIMD3<Double>(centerRoom.x, floorY, centerRoom.z),
                newYawRadians: yawRoom
            ) {
                if preSessionInstanceIds.contains(existing.id),
                    !disqualifiedTier1AnchorIds.contains(existing.id),
                    rigidity == .static,
                    !resolvedOptical.rejectsInteriorDepth
                {
                    currentSessionRigidAnchors[existing.id] = SIMD3<Double>(
                        centerAR.x, centerAR.y - snapshot.primitive.heightMeters * 0.5, centerAR.z)
                }
                pendingChangeEvent = change
                pendingChangeObservation = (SIMD3<Double>(centerRoom.x, floorY, centerRoom.z), yawRoom)
                pendingChangeCandidateInstance = candidateInst
                lastStatusMessage = "检测到「\(existing.name)」附近位姿变化 — 可确认更新原物体或选择「作为新物体添加」"
                return
            } else {
                // Stationary coincidence (< 6 cm & < 8°): preserve existing saved reference pose unchanged
                // and record current-session rigid anchor observation for Tier 1 alignment!
                if preSessionInstanceIds.contains(existing.id),
                    !disqualifiedTier1AnchorIds.contains(existing.id),
                    rigidity == .static,
                    !resolvedOptical.rejectsInteriorDepth
                {
                    currentSessionRigidAnchors[existing.id] = SIMD3<Double>(
                        centerAR.x, centerAR.y - snapshot.primitive.heightMeters * 0.5, centerAR.z)
                } else {
                    currentSessionRigidAnchors.removeValue(forKey: existing.id)
                }
                var updated = existing
                updated.name = cleanName
                updated.rigidity = rigidity
                updated.surfaceOpticalKind = resolvedOptical
                updated.widthMeters = snapshot.primitive.widthMeters
                updated.heightMeters = snapshot.primitive.heightMeters
                updated.depthMeters = resolvedDepth
                updated.widthStdMeters = snapshot.primitive.widthStdMeters
                updated.heightStdMeters = snapshot.primitive.heightStdMeters
                updated.depthStdMeters = snapshot.primitive.depthStdMeters
                updated.depthObserved = snapshot.shape.depthObserved
                updated.hasUnboundedUnknownFace = snapshot.primitive.hasUnboundedUnknownFace
                updated.swingClearanceMeters =
                    rigidity == .articulated ? max(0.45, existing.swingClearanceMeters) : 0.0
                updated.swingOpenEnabled = rigidity == .articulated
                updated.lastObservedEpochId = "epoch-\(currentEpochIndex)"
                roomDocument.measuredInstances[existingIdx] = updated
                saveRoomDocument()
                lastStatusMessage = "已匹配既有锚点「\(cleanName)」（保留原参考坐标，已采集重定位观测）"
                return
            }
        }

        roomDocument.measuredInstances.append(candidateInst)
        currentSessionCreatedInstanceIds.insert(candidateInst.id)
        // Newly created current-session objects are NOT pre-session registration references;
        // do NOT insert them into currentSessionRigidAnchors!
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
            pendingChangeCandidateInstance = nil
            return
        }
        if choice == .addAsSeparateObject, let candidate = pendingChangeCandidateInstance {
            // Keep the existing pre-session instance completely untouched, drop the tentative anchor sample,
            // and add the newly scanned object as its own independent room instance!
            currentSessionRigidAnchors.removeValue(forKey: event.instanceId)
            roomDocument.measuredInstances.append(candidate)
            currentSessionCreatedInstanceIds.insert(candidate.id)
            roomDocument.measuredInstances = RoomLODManager.assignLODs(
                instances: roomDocument.measuredInstances,
                activeFocusInstanceId: nil,
                activeRoomId: candidate.roomId
            )
            saveRoomDocument()
            pendingChangeEvent = nil
            pendingChangeObservation = nil
            pendingChangeCandidateInstance = nil
            lastStatusMessage = "已保留原「\(event.instanceName)」，并将「\(candidate.name)」作为独立新物体加入房间"
            return
        }
        let origBeforeResolution = roomDocument.measuredInstances[idx]
        if choice == .acceptObjectMoved
            && !hasEstablishedRoomFloorFrame
            && hasPreSessionData(inRoomId: origBeforeResolution.roomId)
        {
            if preAlignmentOriginalPoses[event.instanceId] == nil {
                preAlignmentOriginalPoses[event.instanceId] = (
                    origBeforeResolution.xMeters,
                    origBeforeResolution.yMeters,
                    origBeforeResolution.zMeters,
                    origBeforeResolution.yawRadians
                )
            }
            currentSessionPoseUpdatedInstanceIds.insert(event.instanceId)
        }
        roomDocument.measuredInstances[idx] = ChangeDetectionEngine.applyResolution(
            choice,
            to: origBeforeResolution,
            observedPosition: obs.position,
            observedYawRadians: obs.yaw,
            epochId: "epoch-\(currentEpochIndex)"
        )
        // Any resolved change (moved, articulated/soft, or scan outlier) disqualifies this object from the
        // Tier 1 stationary anchor pool while keeping `preSessionInstanceIds` intact so saved-room isolation stays active!
        currentSessionRigidAnchors.removeValue(forKey: event.instanceId)
        disqualifiedTier1AnchorIds.insert(event.instanceId)
        saveRoomDocument()
        pendingChangeEvent = nil
        pendingChangeObservation = nil
        pendingChangeCandidateInstance = nil
        lastStatusMessage = "已处理变化：\(event.instanceName) → \(choice.displayName)"
    }

    /// Extracts true non-rectangular room shell polygon (orthogonalized or raw) + persists marked openings.
    /// Rebases any existing measured furniture, design layouts, and saved openings into the new room origin
    /// so physical AR world positions remain strictly invariant across room re-measurements!
    @discardableResult
    public func autoMeasureRoomShellFromLiDAR() -> String {
        guard let extracted = meshManager.extractRoomFootprint(style: roomFootprintStyle) else {
            let msg = "尚未扫到足够墙面/地面网格，请原地慢转扫四周墙体后再试"
            lastStatusMessage = msg
            return msg
        }
        // If the active room holds pre-session saved data (measured, design, or saved shell openings)
        // that has NOT been aligned to this AR session yet, isolate the newly measured shell into an
        // independent submap rather than rebasing saved objects through an unverified identity transform!
        if !hasEstablishedRoomFloorFrame && hasPreSessionData(inRoomId: roomDocument.activeRoomId) {
            isolateSessionIntoIndependentSubmap(submapId: fallbackSubmapId(for: roomDocument.activeRoomId))
        }
        let oldARFromRoom = arFromRoomTransform
        let newARFromRoom = Transform4DoF(
            tx: extracted.centerXZWorld.x,
            ty: extracted.floorYWorld,
            tz: extracted.centerXZWorld.y,
            yawRadians: 0
        )
        let newRoomFromAR = newARFromRoom.inverted()
        let activeRoomId = roomDocument.activeRoomId

        func rebasePoint(_ pOldRoom: SIMD3<Double>) -> SIMD3<Double> {
            let pAR = oldARFromRoom.apply(to: pOldRoom)
            return newRoomFromAR.apply(to: pAR)
        }
        let deltaYaw = oldARFromRoom.yawRadians - newARFromRoom.yawRadians

        // Rebase all existing measured instances and design-layout instances in the active room
        for i in roomDocument.measuredInstances.indices where roomDocument.measuredInstances[i].roomId == activeRoomId {
            let inst = roomDocument.measuredInstances[i]
            let pNew = rebasePoint(SIMD3<Double>(inst.xMeters, inst.yMeters, inst.zMeters))
            roomDocument.measuredInstances[i].xMeters = pNew.x
            roomDocument.measuredInstances[i].yMeters = max(0.0, pNew.y)
            roomDocument.measuredInstances[i].zMeters = pNew.z
            roomDocument.measuredInstances[i].yawRadians += deltaYaw
        }
        for lIdx in roomDocument.designLayouts.indices {
            for i in roomDocument.designLayouts[lIdx].instances.indices
            where roomDocument.designLayouts[lIdx].instances[i].roomId == activeRoomId {
                let inst = roomDocument.designLayouts[lIdx].instances[i]
                let pNew = rebasePoint(SIMD3<Double>(inst.xMeters, inst.yMeters, inst.zMeters))
                roomDocument.designLayouts[lIdx].instances[i].xMeters = pNew.x
                roomDocument.designLayouts[lIdx].instances[i].yMeters = max(0.0, pNew.y)
                roomDocument.designLayouts[lIdx].instances[i].zMeters = pNew.z
                roomDocument.designLayouts[lIdx].instances[i].yawRadians += deltaYaw
            }
        }

        roomFloorYWorld = extracted.floorYWorld
        arFromRoomTransform = newARFromRoom
        hasEstablishedRoomFloorFrame = true
        arFromRoomByRoomId[activeRoomId] = newARFromRoom
        establishedFloorFrameRoomIds.insert(activeRoomId)
        let roomFromAR = newRoomFromAR

        // Convert confirmed AR 3D opening frames into persistent room coordinates
        let openingRecords: [RoomOpeningRecord] = markedRoomOpenings.map { op in
            let sRoom = roomFromAR.apply(to: SIMD3<Double>(Double(op.startWorld.x), Double(op.startWorld.y), Double(op.startWorld.z)))
            let eRoom = roomFromAR.apply(to: SIMD3<Double>(Double(op.endWorld.x), Double(op.endWorld.y), Double(op.endWorld.z)))
            let floorOff = max(0.0, Double(min(op.startWorld.y, op.endWorld.y)) - extracted.floorYWorld)
            return RoomOpeningRecord(
                id: op.id,
                kind: op.kind,
                label: op.label,
                startX: sRoom.x,
                startZ: sRoom.z,
                endX: eRoom.x,
                endZ: eRoom.z,
                floorOffsetMeters: floorOff,
                heightMeters: Double(op.heightMeters)
            )
        }

        if let idx = roomDocument.rooms.firstIndex(where: { $0.id == roomDocument.activeRoomId }) {
            roomDocument.rooms[idx].widthMeters = extracted.widthMeters
            roomDocument.rooms[idx].depthMeters = extracted.depthMeters
            roomDocument.rooms[idx].heightMeters = extracted.heightMeters
            roomDocument.rooms[idx].footprintPolygon = extracted.polygonRoomXZ
            roomDocument.rooms[idx].footprintStyle = roomFootprintStyle
            if hasExplicitlyClearedRoomOpenings {
                // User explicitly cleared openings -> replace persisted openings with current markers (possibly empty)
                roomDocument.rooms[idx].openings = openingRecords
                hasExplicitlyClearedRoomOpenings = false
            } else {
                // Rebase all previously persisted openings into the updated room coordinate origin first,
                // prune any individually undone committed openings, then merge newly marked session openings!
                for oIdx in roomDocument.rooms[idx].openings.indices {
                    let op = roomDocument.rooms[idx].openings[oIdx]
                    let sNew = rebasePoint(SIMD3<Double>(op.startX, op.floorOffsetMeters, op.startZ))
                    let eNew = rebasePoint(SIMD3<Double>(op.endX, op.floorOffsetMeters, op.endZ))
                    roomDocument.rooms[idx].openings[oIdx].startX = sNew.x
                    roomDocument.rooms[idx].openings[oIdx].startZ = sNew.z
                    roomDocument.rooms[idx].openings[oIdx].endX = eNew.x
                    roomDocument.rooms[idx].openings[oIdx].endZ = eNew.z
                    roomDocument.rooms[idx].openings[oIdx].floorOffsetMeters = max(0.0, sNew.y)
                }
                if !removedOpeningSignatures.isEmpty {
                    let removedMapped = removedOpeningSignatures.map { sig in
                        (
                            id: sig.id,
                            kind: sig.kind,
                            roomPt: roomFromAR.apply(
                                to: SIMD3<Double>(
                                    Double(sig.centerAR.x), Double(sig.baseYAR), Double(sig.centerAR.z))),
                            floorOff: max(0.0, Double(sig.baseYAR) - extracted.floorYWorld)
                        )
                    }
                    roomDocument.rooms[idx].openings.removeAll { savedOp in
                        removedMapped.contains { rm in
                            savedOp.id == rm.id
                                || (savedOp.kind == rm.kind
                                    && hypot(savedOp.centerXZ.x - rm.roomPt.x, savedOp.centerXZ.y - rm.roomPt.z) < 0.35
                                    && abs(savedOp.floorOffsetMeters - rm.floorOff) < 0.30)
                        }
                    }
                    removedOpeningSignatures.removeAll()
                }
                // Match ONLY against previously persisted openings (by stable ID first, or same kind + horizontal/vertical
                // bounds + span), never allowing vertically stacked openings (e.g. doorway + transom window) to overwrite each other!
                let persistedCount = roomDocument.rooms[idx].openings.count
                for newOp in openingRecords {
                    let existingPrefix = roomDocument.rooms[idx].openings.prefix(persistedCount)
                    if let matchIdx = existingPrefix.firstIndex(where: { $0.id == newOp.id })
                        ?? existingPrefix.firstIndex(where: { saved in
                            saved.kind == newOp.kind
                                && simd_distance(saved.centerXZ, newOp.centerXZ) < 0.35
                                && abs(saved.floorOffsetMeters - newOp.floorOffsetMeters) < 0.30
                                && abs(saved.heightMeters - newOp.heightMeters) < 0.30
                                && abs(saved.widthMeters - newOp.widthMeters) < 0.35
                        })
                    {
                        roomDocument.rooms[idx].openings[matchIdx] = newOp
                    } else {
                        roomDocument.rooms[idx].openings.append(newOp)
                    }
                }
            }
            saveRoomDocument()
        }
        let msg = String(
            format: "已提取%@房壳（%d 顶点 · %.2fm×%.2fm · %d 门窗）",
            roomFootprintStyle.displayName,
            extracted.polygonRoomXZ.count,
            extracted.widthMeters,
            extracted.depthMeters,
            openingRecords.count
        )
        lastStatusMessage = msg
        return msg
    }

    /// Copies all Measured Room objects in the active room into the active virtual Design Layout
    /// without mutating Measured World or erasing design instances belonging to other rooms/submaps.
    public func syncMeasuredRoomToActiveDesignLayout() {
        guard let lIdx = roomDocument.designLayouts.firstIndex(where: { $0.id == roomDocument.activeLayoutId }) else { return }
        let otherRooms = roomDocument.designLayouts[lIdx].instances.filter { $0.roomId != roomDocument.activeRoomId }
        let activeMeasured = roomDocument.measuredInstances.filter { $0.roomId == roomDocument.activeRoomId }
        roomDocument.designLayouts[lIdx].instances = otherRooms + activeMeasured
        saveRoomDocument()
        lastStatusMessage = "已将当前房间 \(activeMeasured.count) 件实测物体复制到虚拟排布方案（保留其他房间方案）"
    }

    /// Switches the active room in the room document while preserving each room's own AR transform and floor frame!
    public func selectActiveRoom(id: String) {
        guard roomDocument.rooms.contains(where: { $0.id == id }) else { return }
        let oldId = roomDocument.activeRoomId
        if hasEstablishedRoomFloorFrame {
            arFromRoomByRoomId[oldId] = arFromRoomTransform
            establishedFloorFrameRoomIds.insert(oldId)
        }
        switchRoomOpeningEditState(from: oldId, to: id)
        roomDocument.activeRoomId = id
        roomDocument.measuredInstances = RoomLODManager.assignLODs(
            instances: roomDocument.measuredInstances,
            activeFocusInstanceId: nil,
            activeRoomId: id
        )
        if let savedTf = arFromRoomByRoomId[id] {
            arFromRoomTransform = savedTf
            roomFloorYWorld = savedTf.ty
            hasEstablishedRoomFloorFrame = establishedFloorFrameRoomIds.contains(id)
        } else {
            arFromRoomTransform = Transform4DoF()
            roomFloorYWorld = 0.0
            hasEstablishedRoomFloorFrame = false
        }
        pendingChangeEvent = nil
        pendingChangeObservation = nil
        pendingChangeCandidateInstance = nil
        saveRoomDocument()
    }

    /// Tier 1 Automatic Static-Only Relocalization (excludes articulated doors, soft curtains & mirrors/glass).
    /// Requires >= 2 genuinely matched current-session rigid anchor observations before running 4-DoF RANSAC.
    public func attemptRoomRelocalizationTier1() {
        let targetRoomId = pendingRelocalizationTargetRoomId ?? roomDocument.activeRoomId
        let rigidSaved = RoomLODManager.rigidLocalizationAnchors(
            from: roomDocument.measuredInstances, inRoomId: targetRoomId
        ).filter { preSessionInstanceIds.contains($0.id) && !disqualifiedTier1AnchorIds.contains($0.id) }
        let worldAnchors = rigidSaved.map {
            RigidAnchorObservation(anchorId: $0.id, position: SIMD3<Double>($0.xMeters, $0.yMeters, $0.zMeters))
        }
        // Gather all genuinely matched current-session rigid anchor observations (recorded by instance ID)
        var currentObs: [RigidAnchorObservation] = []
        for saved in rigidSaved {
            if let obsAR = currentSessionRigidAnchors[saved.id] {
                currentObs.append(RigidAnchorObservation(anchorId: saved.id, position: obsAR))
            }
        }
        let res = SubmapRegistrationEngine.attemptTier1AutoAlignment(
            submapId: fallbackSubmapId(for: targetRoomId),
            submapAnchors: currentObs,
            worldAnchors: worldAnchors
        )
        latestRelocalizationResult = res
        if res.outcome == .tier1AutoStaticAligned {
            applySuccessfulRoomAlignment(
                newARFromRoom: res.transformWorldFromSubmap.inverted(), targetRoomId: targetRoomId)
        } else if res.outcome == .tier3IndependentSubmap {
            isolateSessionIntoIndependentSubmap(submapId: res.submapId)
        }
        lastStatusMessage = res.reason
    }

    /// Applies a verified Tier 1 or Tier 2 room transform and rebases ONLY instances created during the
    /// current AR session (never moving pre-session reference objects!) into the aligned target room frame.
    private func applySuccessfulRoomAlignment(newARFromRoom: Transform4DoF, targetRoomId: String) {
        let sourceRoomId = roomDocument.activeRoomId
        let oldARFromRoom = arFromRoomTransform
        let newRoomFromAR = newARFromRoom.inverted()
        let deltaYaw = oldARFromRoom.yawRadians - newARFromRoom.yawRadians
        func rebase(_ pOld: SIMD3<Double>) -> SIMD3<Double> {
            newRoomFromAR.apply(to: oldARFromRoom.apply(to: pOld))
        }

        var shadowIdsToRemove: Set<String> = []
        for i in roomDocument.measuredInstances.indices
        where roomDocument.measuredInstances[i].roomId == sourceRoomId
            && (currentSessionCreatedInstanceIds.contains(roomDocument.measuredInstances[i].id)
                || currentSessionPoseUpdatedInstanceIds.contains(roomDocument.measuredInstances[i].id))
        {
            let inst = roomDocument.measuredInstances[i]
            let pNew = rebase(SIMD3<Double>(inst.xMeters, inst.yMeters, inst.zMeters))
            let newYaw = inst.yawRadians + deltaYaw
            if let originalId = submapShadowForOriginalId[inst.id],
                let origIdx = roomDocument.measuredInstances.firstIndex(where: {
                    $0.id == originalId && $0.roomId == targetRoomId
                })
            {
                roomDocument.measuredInstances[origIdx].xMeters = pNew.x
                roomDocument.measuredInstances[origIdx].yMeters = max(0.0, pNew.y)
                roomDocument.measuredInstances[origIdx].zMeters = pNew.z
                roomDocument.measuredInstances[origIdx].yawRadians = newYaw
                roomDocument.measuredInstances[origIdx].lastObservedEpochId = inst.lastObservedEpochId
                shadowIdsToRemove.insert(inst.id)
                submapShadowForOriginalId.removeValue(forKey: inst.id)
                currentSessionCreatedInstanceIds.remove(inst.id)
                continue
            }
            roomDocument.measuredInstances[i].roomId = targetRoomId
            roomDocument.measuredInstances[i].xMeters = pNew.x
            roomDocument.measuredInstances[i].yMeters = max(0.0, pNew.y)
            roomDocument.measuredInstances[i].zMeters = pNew.z
            roomDocument.measuredInstances[i].yawRadians = newYaw
            if currentSessionPoseUpdatedInstanceIds.contains(inst.id) {
                currentSessionPoseUpdatedInstanceIds.remove(inst.id)
                preAlignmentOriginalPoses.removeValue(forKey: inst.id)
            }
        }
        if !shadowIdsToRemove.isEmpty {
            roomDocument.measuredInstances.removeAll { shadowIdsToRemove.contains($0.id) }
        }
        for lIdx in roomDocument.designLayouts.indices {
            for i in roomDocument.designLayouts[lIdx].instances.indices
            where roomDocument.designLayouts[lIdx].instances[i].roomId == sourceRoomId
                && currentSessionCreatedInstanceIds.contains(roomDocument.designLayouts[lIdx].instances[i].id)
            {
                let inst = roomDocument.designLayouts[lIdx].instances[i]
                let pNew = rebase(SIMD3<Double>(inst.xMeters, inst.yMeters, inst.zMeters))
                roomDocument.designLayouts[lIdx].instances[i].roomId = targetRoomId
                roomDocument.designLayouts[lIdx].instances[i].xMeters = pNew.x
                roomDocument.designLayouts[lIdx].instances[i].yMeters = max(0.0, pNew.y)
                roomDocument.designLayouts[lIdx].instances[i].zMeters = pNew.z
                roomDocument.designLayouts[lIdx].instances[i].yawRadians += deltaYaw
            }
        }

        let carriedSessionOpenings = markedRoomOpenings
        if sourceRoomId != targetRoomId {
            openingEditStateByRoomId[sourceRoomId] = RoomOpeningEditState(
                marked: [],
                cleared: hasExplicitlyClearedRoomOpenings,
                removedSignatures: removedOpeningSignatures
            )
            let targetState = openingEditStateByRoomId[targetRoomId] ?? RoomOpeningEditState()
            let existingTargetIds = Set(targetState.marked.map(\.id))
            markedRoomOpenings = targetState.marked + carriedSessionOpenings.filter { !existingTargetIds.contains($0.id) }
            hasExplicitlyClearedRoomOpenings = targetState.cleared
            removedOpeningSignatures = targetState.removedSignatures
            pendingOpeningPointsWorld.removeAll()
            openingBrushSamplesWorld.removeAll()
            isOpeningBrushActive = false
        }
        relocalizationTargetBySubmapId.removeValue(forKey: sourceRoomId)
        roomDocument.activeRoomId = targetRoomId
        roomDocument.measuredInstances = RoomLODManager.assignLODs(
            instances: roomDocument.measuredInstances,
            activeFocusInstanceId: nil,
            activeRoomId: targetRoomId
        )
        arFromRoomTransform = newARFromRoom
        roomFloorYWorld = newARFromRoom.ty
        hasEstablishedRoomFloorFrame = true
        arFromRoomByRoomId[targetRoomId] = newARFromRoom
        establishedFloorFrameRoomIds.insert(targetRoomId)
        pendingChangeEvent = nil
        pendingChangeObservation = nil
        pendingChangeCandidateInstance = nil
        saveRoomDocument()
    }

    private func hasPreSessionData(inRoomId roomId: String) -> Bool {
        if preSessionShellRoomIds.contains(roomId) {
            return true
        }
        if roomDocument.measuredInstances.contains(where: {
            $0.roomId == roomId
                && (preSessionInstanceIds.contains($0.id) || preAlignmentOriginalPoses[$0.id] != nil)
        }) {
            return true
        }
        if roomDocument.designLayouts.contains(where: { layout in
            layout.instances.contains { $0.roomId == roomId && preSessionInstanceIds.contains($0.id) }
        }) {
            return true
        }
        return false
    }

    /// Creates and activates an isolated independent submap room whenever Tier 1 or Tier 2 registration fails,
    /// while binding the recovery target strictly to that submap so subsequent Tier 2 alignment can still recover
    /// the original saved room without leaking onto other explicitly selected rooms!
    private func isolateSessionIntoIndependentSubmap(submapId: String) {
        let currentId = roomDocument.activeRoomId
        guard hasPreSessionData(inRoomId: currentId) else { return }
        relocalizationTargetBySubmapId[submapId] = relocalizationTargetBySubmapId[currentId] ?? currentId
        if !roomDocument.rooms.contains(where: { $0.id == submapId }) {
            let shortTag = String(submapId.suffix(6))
            let isolatedRoom = RoomShellRecord(
                id: submapId,
                name: "独立子图 \(shortTag)",
                widthMeters: 4.0,
                depthMeters: 4.0,
                heightMeters: 2.6
            )
            roomDocument.rooms.append(isolatedRoom)
        }
        // Migrate any unaligned instances created earlier in THIS session from the saved room into the
        // isolated submap (keeping pre-session saved instances in the original room completely untouched!).
        // If this fallback submap already exists with a cached frame (e.g. from a prior shell scan), reuse
        // its exact transform so previously captured geometry in the submap never shifts!
        let oldARFromRoom = arFromRoomTransform
        let submapTf = arFromRoomByRoomId[submapId] ?? Transform4DoF(tx: 0, ty: oldARFromRoom.ty, tz: 0, yawRadians: 0)
        let submapFromAR = submapTf.inverted()
        let deltaYaw = oldARFromRoom.yawRadians - submapTf.yawRadians
        var submapMovedShadows: [RoomObjectInstance] = []
        for i in roomDocument.measuredInstances.indices
        where roomDocument.measuredInstances[i].roomId == currentId {
            let inst = roomDocument.measuredInstances[i]
            if currentSessionCreatedInstanceIds.contains(inst.id) {
                let pSub = submapFromAR.apply(
                    to: oldARFromRoom.apply(to: SIMD3<Double>(inst.xMeters, inst.yMeters, inst.zMeters)))
                roomDocument.measuredInstances[i].roomId = submapId
                roomDocument.measuredInstances[i].xMeters = pSub.x
                roomDocument.measuredInstances[i].yMeters = max(0.0, pSub.y)
                roomDocument.measuredInstances[i].zMeters = pSub.z
                roomDocument.measuredInstances[i].yawRadians += deltaYaw
            } else if currentSessionPoseUpdatedInstanceIds.contains(inst.id) {
                // Restore the saved room's pre-session pose untouched and carry the current-session moved observation
                // into the isolated submap so Tier 2 alignment can later merge it back without duplication!
                let pSub = submapFromAR.apply(
                    to: oldARFromRoom.apply(to: SIMD3<Double>(inst.xMeters, inst.yMeters, inst.zMeters)))
                var shadow = inst
                shadow.id = UUID().uuidString
                shadow.roomId = submapId
                shadow.xMeters = pSub.x
                shadow.yMeters = max(0.0, pSub.y)
                shadow.zMeters = pSub.z
                shadow.yawRadians += deltaYaw
                submapMovedShadows.append(shadow)
                currentSessionCreatedInstanceIds.insert(shadow.id)
                submapShadowForOriginalId[shadow.id] = inst.id
                if let orig = preAlignmentOriginalPoses.removeValue(forKey: inst.id) {
                    roomDocument.measuredInstances[i].xMeters = orig.x
                    roomDocument.measuredInstances[i].yMeters = orig.y
                    roomDocument.measuredInstances[i].zMeters = orig.z
                    roomDocument.measuredInstances[i].yawRadians = orig.yaw
                }
                currentSessionPoseUpdatedInstanceIds.remove(inst.id)
            }
        }
        roomDocument.measuredInstances.append(contentsOf: submapMovedShadows)
        for lIdx in roomDocument.designLayouts.indices {
            for i in roomDocument.designLayouts[lIdx].instances.indices
            where roomDocument.designLayouts[lIdx].instances[i].roomId == currentId
                && currentSessionCreatedInstanceIds.contains(roomDocument.designLayouts[lIdx].instances[i].id)
            {
                let inst = roomDocument.designLayouts[lIdx].instances[i]
                let pSub = submapFromAR.apply(to: oldARFromRoom.apply(to: SIMD3<Double>(inst.xMeters, inst.yMeters, inst.zMeters)))
                roomDocument.designLayouts[lIdx].instances[i].roomId = submapId
                roomDocument.designLayouts[lIdx].instances[i].xMeters = pSub.x
                roomDocument.designLayouts[lIdx].instances[i].yMeters = max(0.0, pSub.y)
                roomDocument.designLayouts[lIdx].instances[i].zMeters = pSub.z
                roomDocument.designLayouts[lIdx].instances[i].yawRadians += deltaYaw
            }
        }
        // Carry current-session AR opening markers into the isolated submap, while keeping edits to
        // previously persisted openings (cleared/removed flags) strictly scoped to the original room!
        let carriedSessionOpenings = markedRoomOpenings
        openingEditStateByRoomId[currentId] = RoomOpeningEditState(
            marked: [],
            cleared: hasExplicitlyClearedRoomOpenings,
            removedSignatures: removedOpeningSignatures
        )
        let incomingSubmapState = openingEditStateByRoomId[submapId] ?? RoomOpeningEditState()
        let existingSubmapIds = Set(incomingSubmapState.marked.map(\.id))
        markedRoomOpenings = incomingSubmapState.marked + carriedSessionOpenings.filter { !existingSubmapIds.contains($0.id) }
        hasExplicitlyClearedRoomOpenings = incomingSubmapState.cleared
        removedOpeningSignatures = incomingSubmapState.removedSignatures
        pendingOpeningPointsWorld.removeAll()
        openingBrushSamplesWorld.removeAll()
        isOpeningBrushActive = false
        roomDocument.activeRoomId = submapId
        roomDocument.measuredInstances = RoomLODManager.assignLODs(
            instances: roomDocument.measuredInstances,
            activeFocusInstanceId: nil,
            activeRoomId: submapId
        )
        arFromRoomTransform = submapTf
        roomFloorYWorld = submapTf.ty
        arFromRoomByRoomId[submapId] = submapTf
        hasEstablishedRoomFloorFrame = establishedFloorFrameRoomIds.contains(submapId) || abs(submapTf.ty) > 1e-6
        if hasEstablishedRoomFloorFrame {
            establishedFloorFrameRoomIds.insert(submapId)
        }
        pendingChangeEvent = nil
        pendingChangeObservation = nil
        pendingChangeCandidateInstance = nil
        currentSessionRigidAnchors.removeAll()
        saveRoomDocument()
    }

    public func beginTier2CornerRelocalization() {
        isTier2CornerPickMode = true
        tier2PickedARCorners.removeAll()
        tier2TargetFeatures = buildExplicitTier2TargetFeatures()
        if let first = tier2TargetFeatures.first {
            lastStatusMessage = "Tier 2 对齐 [1/2]：请用准星对准「\(first.label)」后点选"
        } else {
            lastStatusMessage = "Tier 2 对齐：请先测量房间轮廓或加入 2 件刚性固定物体"
            isTier2CornerPickMode = false
        }
    }

    private func buildExplicitTier2TargetFeatures() -> [(label: String, worldPoint: SIMD3<Double>)] {
        let targetRoomId = pendingRelocalizationTargetRoomId ?? roomDocument.activeRoomId
        let room = roomDocument.rooms.first { $0.id == targetRoomId } ?? RoomShellRecord()
        if room.footprintPolygon.count >= 3 {
            // Prefer the two farthest vertices of the measured room shell wall polygon (explicit wall corners!)
            var bestI = 0
            var bestJ = 1
            var bestDist = -1.0
            for i in 0..<room.footprintPolygon.count {
                for j in (i + 1)..<room.footprintPolygon.count {
                    let d = hypot(
                        room.footprintPolygon[i].x - room.footprintPolygon[j].x,
                        room.footprintPolygon[i].z - room.footprintPolygon[j].z
                    )
                    if d > bestDist {
                        bestDist = d
                        bestI = i
                        bestJ = j
                    }
                }
            }
            if bestDist >= 0.40 {
                let p1 = room.footprintPolygon[bestI]
                let p2 = room.footprintPolygon[bestJ]
                return [
                    (String(format: "房间墙角 #1 (%.1f, %.1f)m", p1.x, p1.z), SIMD3<Double>(p1.x, 0, p1.z)),
                    (String(format: "房间墙角 #2 (%.1f, %.1f)m", p2.x, p2.z), SIMD3<Double>(p2.x, 0, p2.z)),
                ]
            }
        }
        let rigid = RoomLODManager.rigidLocalizationAnchors(
            from: roomDocument.measuredInstances, inRoomId: targetRoomId)
        if rigid.count >= 2 {
            return [
                ("「\(rigid[0].name)」底部中心", SIMD3(rigid[0].xMeters, rigid[0].yMeters, rigid[0].zMeters)),
                ("「\(rigid[1].name)」底部中心", SIMD3(rigid[1].xMeters, rigid[1].yMeters, rigid[1].zMeters)),
            ]
        }
        return [
            ("房间后左墙角 (-W/2, -D/2)", SIMD3(-room.widthMeters * 0.5, 0, -room.depthMeters * 0.5)),
            ("房间后右墙角 (+W/2, -D/2)", SIMD3(room.widthMeters * 0.5, 0, -room.depthMeters * 0.5)),
        ]
    }

    public func pickTier2CornerAtReticle() {
        guard let hit = surfaceReticle else {
            lastStatusMessage = "请先将准星对准真实刚性特征点表面"
            return
        }
        if tier2TargetFeatures.count < 2 {
            tier2TargetFeatures = buildExplicitTier2TargetFeatures()
        }
        let pt = SIMD3<Double>(Double(hit.worldPosition.x), Double(hit.worldPosition.y), Double(hit.worldPosition.z))
        tier2PickedARCorners.append(pt)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()

        if tier2PickedARCorners.count >= 2 {
            let targetRoomId = pendingRelocalizationTargetRoomId ?? roomDocument.activeRoomId
            let roomTargets = tier2TargetFeatures.prefix(2).map(\.worldPoint)
            let res = SubmapRegistrationEngine.applyTier2ManualPointAlignment(
                submapId: fallbackSubmapId(for: targetRoomId),
                pickedSubmapPoints: Array(tier2PickedARCorners.prefix(2)),
                pickedWorldPoints: Array(roomTargets)
            )
            latestRelocalizationResult = res
            if res.outcome == .tier2HumanAssistedAligned {
                applySuccessfulRoomAlignment(
                    newARFromRoom: res.transformWorldFromSubmap.inverted(), targetRoomId: targetRoomId)
            } else if res.outcome == .tier3IndependentSubmap {
                isolateSessionIntoIndependentSubmap(submapId: res.submapId)
            }
            isTier2CornerPickMode = false
            tier2PickedARCorners.removeAll()
            lastStatusMessage = res.reason
        } else {
            let nextLabel = tier2TargetFeatures.count > 1 ? tier2TargetFeatures[1].label : "第 2 个特征点"
            lastStatusMessage = "已选 [1/2]，请对准「\(nextLabel)」后点选"
        }
    }

    public func exportSnapshotToOBJFile(
        snapshot: CompletedObjectSnapshot,
        name: String,
        rigidity: ObjectRigidity,
        opticalKind: SurfaceOpticalKind? = nil,
        trimTopMeters: Double = 0.0
    ) -> URL? {
        let clampedTrim = max(0.0, trimTopMeters)
        var exportPrimitive = snapshot.primitive
        var exportShape = snapshot.shape
        if clampedTrim > 1e-6 {
            let trimmedBoxH = max(0.04, exportPrimitive.heightMeters - clampedTrim)
            exportPrimitive.heightMeters = trimmedBoxH
            exportShape.boxState.heightMeters = trimmedBoxH
            if exportShape.detectedKind == .planar {
                exportShape.planeHeightMeters = max(0.04, exportShape.planeHeightMeters - clampedTrim)
            }
        }
        let tempAsset = PersonalObjectAsset(
            id: snapshot.id,
            name: name.isEmpty ? "ScannedObject" : name,
            rigidity: rigidity,
            surfaceOpticalKind: opticalKind ?? snapshot.surfaceOpticalKind,
            primitive: exportPrimitive,
            fittedShape: exportShape
        )
        let objText = RoomGeometryExporter.exportAssetOBJ(
            asset: tempAsset,
            shapeKind: exportShape.detectedKind,
            cylinderRadiusMeters: exportShape.cylinderRadiusMeters,
            planeWidthMeters: exportShape.planeWidthMeters,
            planeHeightMeters: exportShape.planeHeightMeters,
            depthObserved: exportShape.depthObserved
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
                .filter { $0.roomId == room.id }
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
                .filter { $0.roomId == room.id }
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
        let targetCenter: SIMD3<Float>
        if let prim = activePrimitive, prim.initialized {
            targetCenter = SIMD3<Float>(
                Float(prim.centerWorld.x), Float(prim.centerWorld.y), Float(prim.centerWorld.z))
        } else if let seed = selectedSeedWorldPos {
            targetCenter = seed
        } else {
            targetCenter =
                camPos
                + SIMD3<Float>(-latestCameraTransform.columns.2.x, -latestCameraTransform.columns.2.y, -latestCameraTransform.columns.2.z)
        }

        // Bucket by BOTH camera azimuth around object (12 sectors) AND camera aim pitch (3 bands: down / level / up)!
        // Standing in front of a shoe cabinet and tilting from top -> front -> bottom lands in DISTINCT bins.
        let rel = camPos - targetCenter
        let az = atan2(rel.x, rel.z)
        let azBin = min(11, max(0, Int(((az + Float.pi) / (2.0 * Float.pi)) * 12.0)))
        let camFwd = simd_normalize(
            SIMD3<Float>(-latestCameraTransform.columns.2.x, -latestCameraTransform.columns.2.y, -latestCameraTransform.columns.2.z))
        let pitchBin: Int
        if camFwd.y < -0.30 {
            pitchBin = 0  // looking down at top / floor
        } else if camFwd.y > 0.18 {
            pitchBin = 2  // looking up
        } else {
            pitchBin = 1  // level at front / side wall
        }
        let binKey = pitchBin * 12 + azBin

        if !force, let existing = textureKeyframesByBin[binKey] {
            let oldDist = simd_distance(existing.cameraWorldPosition, targetCenter)
            let newDist = simd_distance(camPos, targetCenter)
            let oldFwd = simd_normalize(
                SIMD3<Float>(
                    -existing.cameraTransform.columns.2.x, -existing.cameraTransform.columns.2.y, -existing.cameraTransform.columns.2.z))
            let aimChanged = simd_dot(oldFwd, camFwd) < 0.975
            if !aimChanged && abs(newDist - 1.15) >= abs(oldDist - 1.15) - 0.10 {
                return
            }
        }

        let depthMap = currentDepthMap
        guard
            let kf = SurfaceTextureBaker.makeKeyframe(
                pixelBuffer: pb,
                depthMap: depthMap,
                cameraTransform: latestCameraTransform,
                intrinsics: latestCameraIntrinsics,
                timestamp: CACurrentMediaTime()
            )
        else { return }
        if force {
            manualTextureKeyframes.append(kf)
            if manualTextureKeyframes.count > 10 {
                manualTextureKeyframes.removeFirst()
            }
        } else {
            textureKeyframesByBin[binKey] = kf
        }
    }

    /// Switches from the 3D Virtual Preview straight into real-world AR Placement with this finished object's baked textures!
    public func switchPreviewToARPlacement(
        snapshot: CompletedObjectSnapshot,
        name: String,
        rigidity: ObjectRigidity,
        opticalKind: SurfaceOpticalKind,
        trimTopMeters: Double = 0.0
    ) {
        // Keep the original untrimmed snapshot for virtual preview restoration so returning from AR never double-trims!
        suspendedReviewSnapshot = snapshot
        completedSnapshot = nil
        let placementSnap = snapshot.applyingTopTrim(trimTopMeters)
        placementTargetName = name.isEmpty ? "当前成品" : name
        placementWidthMeters = placementSnap.primitive.widthMeters
        placementHeightMeters = placementSnap.primitive.heightMeters
        let isHorizPlanar = placementSnap.shape.detectedKind == .planar && abs(placementSnap.shape.planeNormalY) >= 0.5
        placementDepthMeters =
            max(0.05, (placementSnap.shape.depthObserved || isHorizPlanar) ? placementSnap.primitive.depthMeters : 0.05)
        placementWidthStdMeters = placementSnap.primitive.widthStdMeters
        placementHeightStdMeters = placementSnap.primitive.heightStdMeters
        placementDepthStdMeters = placementSnap.primitive.depthStdMeters
        placementRigidity = rigidity
        placementOpticalKind = opticalKind
        placementDepthObserved = placementSnap.shape.depthObserved
        placementHasUnboundedUnknownFace = placementSnap.primitive.hasUnboundedUnknownFace
        placementSwingMeters = rigidity == .articulated ? 0.42 : 0.0
        placementShowSwing = (rigidity == .articulated)
        setPlacementBakedTextures(snapshot.bakedTextures)
        isPlacementAnchored = false
        placementPitchRadians = 0
        placementRollRadians = 0
        placementScaleFactor = 1.0
        if let hit = surfaceReticle {
            placementBaseCenter = hit.worldPosition
        }
        hasExplicitPlacementTarget = true
        appScanMode = .arPlacement
        evaluateARPlacementCollision()
        lastStatusMessage = "AR 试放预览（带实拍贴图）：对准空位查看实尺虚影"
    }

    public func returnToVirtualPreviewFromARPlacement() {
        guard let snap = suspendedReviewSnapshot else { return }
        suspendedReviewSnapshot = nil
        appScanMode = .singleObject
        workflowStage = .completed
        completedSnapshot = snap
    }

    // MARK: - Interactive Single-Face Texture Retake (from 3D Preview)

    public func beginFaceTextureRetake(face: PrimitiveFace, snapshot: CompletedObjectSnapshot) {
        faceRetakeSnapshot = snapshot
        faceRetakeTarget = face
        completedSnapshot = nil
        appScanMode = .singleObject
        lastStatusMessage = "补拍「\(face.displayName)」：请正对该面后点击下方拍照"
    }

    public func captureFaceTextureRetakeNow() {
        guard let face = faceRetakeTarget, let snap = faceRetakeSnapshot else { return }
        guard let pb = currentPixelBuffer else {
            lastStatusMessage = "暂无实时相机画面，请稍候重试"
            return
        }
        let depthMap = currentDepthMap
        guard
            let kf = SurfaceTextureBaker.makeKeyframe(
                pixelBuffer: pb,
                depthMap: depthMap,
                cameraTransform: latestCameraTransform,
                intrinsics: latestCameraIntrinsics,
                timestamp: CACurrentMediaTime()
            ),
            let newFaceImg = SurfaceTextureBaker.bakeSingleFaceFromRetake(
                face: face,
                shape: snap.shape,
                primitive: snap.primitive,
                opticalKind: snap.surfaceOpticalKind,
                keyframe: kf,
                existingImage: snap.bakedTextures.faceImages[face]
            )
        else {
            lastStatusMessage = "补拍矫正失败，请稍微后退重新对准该面"
            return
        }

        // Also keep this crisp retake frame in manualTextureKeyframes for future refits
        manualTextureKeyframes.append(kf)
        var updatedTex = snap.bakedTextures
        updatedTex.faceImages[face] = newFaceImg
        updatedTex.observedFaces.insert(face)
        updatedTex.keyframeCountUsed = max(updatedTex.keyframeCountUsed, textureKeyframes.count)

        let updatedSnap = CompletedObjectSnapshot(
            shape: snap.shape,
            primitive: snap.primitive,
            previewContourSegments: snap.previewContourSegments,
            realScannedMesh: snap.realScannedMesh,
            realMeshVertexColors: snap.realMeshVertexColors,
            keyframeCount: snap.keyframeCount + 1,
            sourceBundleId: snap.sourceBundleId,
            surfaceOpticalKind: snap.surfaceOpticalKind,
            bakedTextures: updatedTex
        )
        if suspendedReviewDraft?.snapshotId == snap.id {
            suspendedReviewDraft?.snapshotId = updatedSnap.id
        }
        faceRetakeTarget = nil
        faceRetakeSnapshot = nil
        workflowStage = .completed
        completedSnapshot = updatedSnap
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        lastStatusMessage = "已用正拍矫正图更新「\(face.displayName)」贴图 ✓"
    }

    public func cancelFaceTextureRetake() {
        guard let snap = faceRetakeSnapshot else {
            faceRetakeTarget = nil
            return
        }
        faceRetakeTarget = nil
        faceRetakeSnapshot = nil
        workflowStage = .completed
        completedSnapshot = snap
    }

    public var firstUnobservedHeightOpening: RoomOpeningMarker? {
        markedRoomOpenings.last(where: { !$0.heightObserved })
    }

    public func adjustLatestOpeningHeight(deltaMeters: Float, openingId: String? = nil) {
        let targetIdx =
            openingId.flatMap { id in markedRoomOpenings.firstIndex(where: { $0.id == id }) }
            ?? markedRoomOpenings.lastIndex(where: { !$0.heightObserved })
            ?? markedRoomOpenings.indices.last
        guard let idx = targetIdx else { return }
        markedRoomOpenings[idx].heightMeters = max(0.40, min(3.20, markedRoomOpenings[idx].heightMeters + deltaMeters))
        markedRoomOpenings[idx].heightObserved = true
        refreshLiveRoomShellEstimate()
        lastStatusMessage = String(
            format: "已手动确认「%@」高度 %.2fm",
            markedRoomOpenings[idx].label, markedRoomOpenings[idx].heightMeters
        )
    }

    public func applyOpeningHeightPreset(meters: Float, openingId: String? = nil) {
        let targetIdx =
            openingId.flatMap { id in markedRoomOpenings.firstIndex(where: { $0.id == id }) }
            ?? markedRoomOpenings.lastIndex(where: { !$0.heightObserved })
            ?? markedRoomOpenings.indices.last
        guard let idx = targetIdx else { return }
        markedRoomOpenings[idx].heightMeters = max(0.40, min(3.20, meters))
        markedRoomOpenings[idx].heightObserved = true
        refreshLiveRoomShellEstimate()
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        lastStatusMessage = String(format: "已为「%@」应用高度 %.2fm ✓", markedRoomOpenings[idx].label, meters)
    }

    public func refreshLiveRoomShellEstimate() {
        let extracted = meshManager.extractRoomFootprint(style: roomFootprintStyle)
        let currentFloorY: Float = extracted.map { Float($0.floorYWorld) } ?? Float(roomFloorYWorld)
        let currentCeilingY: Float = extracted.map { Float($0.floorYWorld + $0.heightMeters) } ?? (currentFloorY + 2.65)

        // Continuously re-check any opening whose top header wasn't scanned yet:
        // The moment the user tilts the phone up and LiDAR sees the lintel, auto-lock to solid GREEN!
        for idx in markedRoomOpenings.indices where !markedRoomOpenings[idx].heightObserved {
            let op = markedRoomOpenings[idx]
            let det = meshManager.detectOpeningHeightFromWallSlice(
                kind: op.kind,
                startWorld: op.startWorld,
                endWorld: op.endWorld,
                floorY: currentFloorY,
                ceilingY: currentCeilingY,
                referencePointY: op.startWorld.y + op.heightMeters * 0.5
            )
            if det.heightObserved {
                markedRoomOpenings[idx].startWorld.y = det.baseY
                markedRoomOpenings[idx].endWorld.y = det.baseY
                markedRoomOpenings[idx].heightMeters = det.heightMeters
                markedRoomOpenings[idx].heightObserved = true
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                lastStatusMessage = String(
                    format: "✓ 已扫到过梁，自动锁定「%@」真实高度 %.2fm",
                    op.label, det.heightMeters
                )
            }
        }

        let openingFrames: [RoomOpeningFrame3D] = markedRoomOpenings.map { op in
            RoomOpeningFrame3D(
                kind: op.kind,
                startWorld: op.startWorld,
                endWorld: op.endWorld,
                heightMeters: op.heightMeters,
                heightObserved: op.heightObserved
            )
        }
        if let extracted {
            let cx = Float(extracted.centerXZWorld.x)
            let cz = Float(extracted.centerXZWorld.y)
            let worldPoly = extracted.polygonRoomXZ.map { SIMD2<Float>(Float($0.x) + cx, Float($0.z) + cz) }
            roomFloorYWorld = extracted.floorYWorld
            liveRoomShellPreview = RoomShellOverlayPreview(
                centerXZ: SIMD2<Float>(cx, cz),
                floorY: Float(extracted.floorYWorld),
                widthMeters: Float(extracted.widthMeters),
                depthMeters: Float(extracted.depthMeters),
                heightMeters: Float(extracted.heightMeters),
                polygonWorldXZ: worldPoly,
                openingsWorld: openingFrames,
                pendingOpeningPointsWorld: pendingOpeningPointsWorld
            )
        } else if isSimulatorDemoMode {
            let demoPoly: [SIMD2<Float>] = [
                SIMD2(-2.0, -2.5), SIMD2(2.0, -2.5), SIMD2(2.0, 0.8),
                SIMD2(0.8, 0.8), SIMD2(0.8, -1.0), SIMD2(-0.8, -1.0),
                SIMD2(-0.8, 0.8), SIMD2(-2.0, 0.8),
            ]
            liveRoomShellPreview = RoomShellOverlayPreview(
                centerXZ: SIMD2<Float>(0, -1.0),
                floorY: -0.5,
                widthMeters: 4.0,
                depthMeters: 3.3,
                heightMeters: 2.6,
                polygonWorldXZ: demoPoly,
                openingsWorld: openingFrames,
                pendingOpeningPointsWorld: pendingOpeningPointsWorld
            )
        }
    }

    private func resolveLiveFloorY(near referencePoint: SIMD3<Float>) -> Float {
        if let meshFloor = meshManager.estimateNearestFloorY(near: referencePoint) {
            roomFloorYWorld = Double(meshFloor)
            return meshFloor
        }
        if let frame = session.currentFrame {
            let planeYs = frame.anchors.compactMap { anchor -> Float? in
                guard let plane = anchor as? ARPlaneAnchor, plane.alignment == .horizontal else { return nil }
                return plane.transform.columns.3.y
            }
            if let lowest = planeYs.min() {
                roomFloorYWorld = Double(lowest)
                return lowest
            }
        }
        let camY = latestCameraTransform.columns.3.y
        let fallback = (abs(roomFloorYWorld) > 1e-4) ? Float(roomFloorYWorld) : (camY - 1.35)
        return fallback
    }

    // MARK: - Full-Room Doorway / Window Marking (2-Point Default | Precision 3-Point | Hold-to-Brush)

    public func markOpeningPointAtReticle() {
        let hitPos: SIMD3<Float>
        if isSimulatorDemoMode {
            let simPts: [SIMD3<Float>] = [
                SIMD3(-0.45, -0.5, -2.5), SIMD3(0.45, -0.5, -2.5), SIMD3(0.45, 1.55, -2.5),
            ]
            hitPos = simPts[min(pendingOpeningPointsWorld.count, simPts.count - 1)]
        } else if let ret = surfaceReticle {
            hitPos = ret.worldPosition
        } else {
            lastStatusMessage = "请先将准星对准门框/窗框边缘表面"
            return
        }

        pendingOpeningPointsWorld.append(hitPos)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()

        let required = (roomOpeningMarkMode == .precisionThreePoint) ? 3 : 2
        if pendingOpeningPointsWorld.count >= required {
            let p0 = pendingOpeningPointsWorld[0]
            let p1 = pendingOpeningPointsWorld[1]
            let liveFloor = resolveLiveFloorY(near: (p0 + p1) * 0.5)
            let estCeilingY = liveRoomShellPreview.map { $0.floorY + $0.heightMeters } ?? (liveFloor + 2.65)
            let baseY: Float
            let h: Float
            let isHeightObserved: Bool

            if required == 3 {
                let p2 = pendingOpeningPointsWorld[2]
                let allYs = [p0.y, p1.y, p2.y]
                let yMin = allYs.min() ?? liveFloor
                let yMax = allYs.max() ?? (liveFloor + 2.05)
                if roomOpeningKind == .doorway {
                    baseY = liveFloor
                    h = max(1.60, min(2.80, yMax - liveFloor))
                } else {
                    baseY = yMin
                    h = max(0.35, min(2.60, yMax - yMin))
                }
                isHeightObserved = true
            } else {
                // First query real LiDAR wall slice for lintel / sill before falling back to dashed look-up prompt!
                let dy = abs(p1.y - p0.y)
                if roomOpeningKind == .window && dy >= 0.35 {
                    baseY = min(p0.y, p1.y)
                    h = max(0.35, min(2.50, dy))
                    isHeightObserved = true
                } else {
                    let det = meshManager.detectOpeningHeightFromWallSlice(
                        kind: roomOpeningKind,
                        startWorld: p0,
                        endWorld: p1,
                        floorY: liveFloor,
                        ceilingY: estCeilingY,
                        referencePointY: 0.5 * (p0.y + p1.y)
                    )
                    // In 2-point mode the two taps identify left/right jambs (not the lintel), so only lock
                    // doorway height from genuine LiDAR lintel evidence (never from a high jamb tap)!
                    baseY = det.baseY
                    h = det.heightMeters
                    isHeightObserved = det.heightObserved
                }
            }
            let startW = SIMD3<Float>(p0.x, baseY, p0.z)
            let endW = SIMD3<Float>(p1.x, baseY, p1.z)
            let width = hypot(endW.x - startW.x, endW.z - startW.z)
            if width < 0.15 {
                lastStatusMessage = "两点距离过近（<15cm），请重新标记左右边框"
                pendingOpeningPointsWorld.removeAll()
                refreshLiveRoomShellEstimate()
                return
            }
            let num = markedRoomOpenings.filter { $0.kind == roomOpeningKind }.count + 1
            let marker = RoomOpeningMarker(
                kind: roomOpeningKind,
                label: "\(roomOpeningKind.displayName)\(num)",
                startWorld: startW,
                endWorld: endW,
                heightMeters: h,
                heightObserved: isHeightObserved
            )
            markedRoomOpenings.append(marker)
            pendingOpeningPointsWorld.removeAll()
            refreshLiveRoomShellEstimate()
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            if isHeightObserved {
                lastStatusMessage = String(format: "✓ 已标出「%@」宽 %.2fm × 实测高 %.2fm", marker.label, width, h)
            } else {
                lastStatusMessage = String(format: "已标「%@」宽 %.2fm — 请抬头扫过门顶/窗顶以自动锁定真实高度", marker.label, width)
            }
        } else {
            let nextHint =
                (pendingOpeningPointsWorld.count == 1)
                ? "已定第 1 点 (1/\(required))，请对准另一侧边框"
                : "已定左右框 (2/3)，请对准顶部高度点"
            lastStatusMessage = nextHint
            refreshLiveRoomShellEstimate()
        }
    }

    public func beginOpeningBrushStroke() {
        isOpeningBrushActive = true
        openingBrushSamplesWorld.removeAll()
        sampleOpeningBrushAtReticle()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    public func sampleOpeningBrushAtReticle() {
        guard isOpeningBrushActive, let hit = surfaceReticle else { return }
        if let last = openingBrushSamplesWorld.last, simd_distance(last, hit.worldPosition) < 0.04 { return }
        openingBrushSamplesWorld.append(hit.worldPosition)
        pendingOpeningPointsWorld = [openingBrushSamplesWorld.first!, openingBrushSamplesWorld.last!]
        refreshLiveRoomShellEstimate()
    }

    public func endOpeningBrushStroke() {
        guard isOpeningBrushActive else { return }
        isOpeningBrushActive = false
        defer {
            openingBrushSamplesWorld.removeAll()
            pendingOpeningPointsWorld.removeAll()
            refreshLiveRoomShellEstimate()
        }
        guard openingBrushSamplesWorld.count >= 2 else {
            lastStatusMessage = "涂抹范围过短，请按住从左框扫到右框"
            return
        }
        var bestA = openingBrushSamplesWorld.first!
        var bestB = openingBrushSamplesWorld.last!
        var bestDist: Float = 0
        for i in 0..<openingBrushSamplesWorld.count {
            for j in (i + 1)..<openingBrushSamplesWorld.count {
                let d = hypot(
                    openingBrushSamplesWorld[j].x - openingBrushSamplesWorld[i].x,
                    openingBrushSamplesWorld[j].z - openingBrushSamplesWorld[i].z
                )
                if d > bestDist {
                    bestDist = d
                    bestA = openingBrushSamplesWorld[i]
                    bestB = openingBrushSamplesWorld[j]
                }
            }
        }
        guard bestDist >= 0.20 else {
            lastStatusMessage = "涂抹宽度不足 20cm，请横扫整个门洞/窗户"
            return
        }
        let midPt = (bestA + bestB) * 0.5
        let liveFloor = resolveLiveFloorY(near: midPt)
        let estCeilingY = liveRoomShellPreview.map { $0.floorY + $0.heightMeters } ?? (liveFloor + 2.65)
        let ys = openingBrushSamplesWorld.map(\.y)
        let minY = ys.min() ?? liveFloor
        let maxY = ys.max() ?? (liveFloor + 1.2)
        let det = meshManager.detectOpeningHeightFromWallSlice(
            kind: roomOpeningKind,
            startWorld: bestA,
            endWorld: bestB,
            floorY: liveFloor,
            ceilingY: estCeilingY,
            referencePointY: 0.5 * (minY + maxY)
        )
        let baseY: Float
        let finalH: Float
        let isHeightObserved: Bool
        if roomOpeningKind == .doorway {
            // Require real LiDAR lintel evidence before locking doorway height in brush mode too!
            baseY = det.baseY
            finalH = det.heightMeters
            isHeightObserved = det.heightObserved
        } else if (maxY - minY) >= 0.45 {
            baseY = minY
            finalH = min(2.50, maxY - minY)
            isHeightObserved = true
        } else {
            baseY = det.baseY
            finalH = det.heightMeters
            isHeightObserved = det.heightObserved
        }
        let num = markedRoomOpenings.filter { $0.kind == roomOpeningKind }.count + 1
        let marker = RoomOpeningMarker(
            kind: roomOpeningKind,
            label: "\(roomOpeningKind.displayName)\(num)",
            startWorld: SIMD3<Float>(bestA.x, baseY, bestA.z),
            endWorld: SIMD3<Float>(bestB.x, baseY, bestB.z),
            heightMeters: finalH,
            heightObserved: isHeightObserved
        )
        markedRoomOpenings.append(marker)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        if isHeightObserved {
            lastStatusMessage = String(format: "✓ 已涂抹标出「%@」宽 %.2fm × 实测高 %.2fm", marker.label, bestDist, finalH)
        } else {
            lastStatusMessage = String(format: "已涂抹「%@」宽 %.2fm — 请抬头扫过门顶/窗顶以自动锁定真实高度", marker.label, bestDist)
        }
    }

    public func undoLastRoomOpening() {
        if !pendingOpeningPointsWorld.isEmpty {
            pendingOpeningPointsWorld.removeLast()
        } else if let removed = markedRoomOpenings.popLast() {
            removedOpeningSignatures.append(
                RemovedOpeningSignature(
                    id: removed.id,
                    kind: removed.kind,
                    centerAR: (removed.startWorld + removed.endWorld) * 0.5,
                    baseYAR: min(removed.startWorld.y, removed.endWorld.y)
                )
            )
        }
        refreshLiveRoomShellEstimate()
    }

    public func clearRoomOpenings() {
        markedRoomOpenings.removeAll()
        pendingOpeningPointsWorld.removeAll()
        openingBrushSamplesWorld.removeAll()
        removedOpeningSignatures.removeAll()
        hasExplicitlyClearedRoomOpenings = true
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

    private func setPlacementBakedTextures(_ textures: BakedObjectTextures) {
        placementBakedTextures = textures
        placementTextureVersion += 1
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
            placementHeightStdMeters = prim.heightStdMeters
            placementDepthStdMeters = prim.depthStdMeters
            placementRigidity = .static
            placementOpticalKind = activeOpticalKind
            placementDepthObserved = activeShape?.depthObserved ?? true
            placementHasUnboundedUnknownFace = prim.hasUnboundedUnknownFace
            placementSwingMeters = 0.0
            placementShowSwing = false
            if placementBakedTextures == nil {
                setPlacementBakedTextures(
                    SurfaceTextureBaker.makeProceduralPresetTextures(name: placementTargetName, opticalKind: activeOpticalKind))
            }
        } else if placementBakedTextures == nil {
            setPlacementBakedTextures(SurfaceTextureBaker.makeProceduralPresetTextures(name: placementTargetName))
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
        hasExplicitPlacementTarget = true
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
        placementHeightStdMeters = 0.012
        placementDepthStdMeters = 0.012
        placementRigidity = swing > 0.05 ? .articulated : .static
        placementOpticalKind = .standard
        placementDepthObserved = true
        placementHasUnboundedUnknownFace = false
        placementSwingMeters = swing
        placementShowSwing = swing > 0.05
        setPlacementBakedTextures(SurfaceTextureBaker.makeProceduralPresetTextures(name: name))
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
        placementHeightStdMeters = asset.primitive.heightStdMeters
        placementDepthStdMeters = asset.primitive.depthStdMeters
        placementRigidity = asset.rigidity
        placementOpticalKind = asset.surfaceOpticalKind
        placementDepthObserved = asset.fittedShape?.depthObserved ?? true
        placementHasUnboundedUnknownFace = asset.primitive.hasUnboundedUnknownFace
        placementSwingMeters = asset.rigidity == .articulated ? max(0.40, asset.articulatedSwingMeters) : asset.articulatedSwingMeters
        placementShowSwing = asset.rigidity == .articulated
        if let diskTex = SurfaceTextureBaker.loadAssetTextures(assetId: asset.id) {
            setPlacementBakedTextures(diskTex)
        } else {
            setPlacementBakedTextures(
                SurfaceTextureBaker.makeProceduralPresetTextures(name: asset.name, opticalKind: asset.surfaceOpticalKind))
        }
    }

    public func togglePlacementAnchor() {
        if !isPlacementAnchored, let hit = surfaceReticle {
            placementBaseCenter = hit.worldPosition
            applyPlacementGravityAndContact(snapToWallIfApplicable: false)
        }
        isPlacementAnchored.toggle()
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        evaluateARPlacementCollision()
        lastStatusMessage = isPlacementAnchored ? "已落位固定「\(placementTargetName)」，可绕行查看或微调旋转" : "已解除固定，虚影恢复跟随准星移动"
    }

    public func rotatePlacement(deltaDegrees: Float) {
        placementYawRadians += deltaDegrees * .pi / 180.0
        applyPlacementGravityAndContact(snapToWallIfApplicable: false)
        evaluateARPlacementCollision()
    }

    public func nudgePlacement(dxMeters: Float = 0, dyMeters: Float = 0, dzMeters: Float = 0) {
        let c = cos(placementYawRadians)
        let s = sin(placementYawRadians)
        let right = SIMD3<Float>(c, 0, -s)
        let fwd = SIMD3<Float>(s, 0, c)
        placementBaseCenter += right * dxMeters + fwd * dzMeters
        if placementContactMode == .wallMounted {
            placementWallMountHeightMeters = max(0.0, min(2.30, placementWallMountHeightMeters + Double(dyMeters)))
        }
        applyPlacementGravityAndContact(snapToWallIfApplicable: false)
        evaluateARPlacementCollision()
    }

    private func detectPlacementFloorY() -> Float {
        let camPos = SIMD3<Float>(
            latestCameraTransform.columns.3.x, latestCameraTransform.columns.3.y, latestCameraTransform.columns.3.z)
        if let meshFloor = meshManager.estimateNearestFloorY(near: placementBaseCenter) {
            return meshFloor
        }
        if let frame = session.currentFrame {
            let planeYs = frame.anchors.compactMap { anchor -> Float? in
                guard let plane = anchor as? ARPlaneAnchor, plane.alignment == .horizontal else { return nil }
                return plane.transform.columns.3.y
            }
            if let minPlaneY = planeYs.min() {
                return minPlaneY
            }
        }
        if hasEstablishedRoomFloorFrame {
            return Float(roomFloorYWorld)
        }
        if let hit = surfaceReticle, hit.worldNormal.y > 0.7 {
            return hit.worldPosition.y
        }
        return camPos.y - 1.35
    }

    /// Exact lowest-corner world Y offset relative to `placementBaseCenter.y` for any pitch/roll/scale orientation.
    private func placementLowestCornerYOffset() -> Float {
        let qRot =
            simd_quatf(angle: placementYawRadians, axis: SIMD3<Float>(0, 1, 0))
            * simd_quatf(angle: placementPitchRadians, axis: SIMD3<Float>(1, 0, 0))
            * simd_quatf(angle: placementRollRadians, axis: SIMD3<Float>(0, 0, 1))
        let axX = qRot.act(SIMD3<Float>(1, 0, 0))
        let axY = qRot.act(SIMD3<Float>(0, 1, 0))
        let axZ = qRot.act(SIMD3<Float>(0, 0, 1))
        let sc = max(0.25, min(3.0, placementScaleFactor))
        let hw = Float(placementWidthMeters) * 0.5 * sc
        let h = Float(placementHeightMeters) * sc
        let hd = Float(placementDepthMeters) * 0.5 * sc
        return min(0, axY.y * h) - abs(axX.y) * hw - abs(axZ.y) * hd
    }

    /// Enforces physical gravity & architectural contact so furniture NEVER floats unsupported in open air!
    public func applyPlacementGravityAndContact(snapToWallIfApplicable: Bool = false) {
        let floorY = detectPlacementFloorY()
        let minYOff = placementLowestCornerYOffset()
        let sc = max(0.25, min(3.0, placementScaleFactor))
        let effDims = placementFloorFace.effectiveDimensions(
            width: placementWidthMeters * Double(sc),
            height: placementHeightMeters * Double(sc),
            depth: placementDepthMeters * Double(sc)
        )

        switch placementContactMode {
        case .floorGravity:
            placementBaseCenter.y = floorY - minYOff
            placementSupportLabel = "\(placementFloorFace.displayName) · 离地 0cm"

        case .floorAndWallFlush:
            if snapToWallIfApplicable {
                _ = snapPlacementToNearestLiDARWall(keepOnFloor: true)
            } else {
                placementBaseCenter.y = floorY - minYOff
                placementSupportLabel = "\(placementFloorFace.displayName) + \(placementWallFace.displayName)"
            }

        case .stackOnSupport:
            let halfW = Float(effDims.width * 0.5)
            let halfD = Float(effDims.depth * 0.5)
            let centerXZ = SIMD2<Float>(placementBaseCenter.x, placementBaseCenter.z)
            let meshSupport = meshManager.findSupportSurfaceY(
                under: centerXZ,
                halfW: halfW,
                halfD: halfD,
                yawRadians: placementYawRadians,
                floorY: floorY
            )
            var bestSupportY = meshSupport.supportY
            var supportName = meshSupport.isElevatedSupport ? "实测台面" : "地面"

            // Also check saved room furniture in the active room so users can stack directly onto previously placed items!
            if hasEstablishedRoomFloorFrame {
                let activeRoomId = roomDocument.activeRoomId
                let roomFromAR = arFromRoomTransform.inverted()
                let probeRoom = roomFromAR.apply(
                    to: SIMD3<Double>(Double(placementBaseCenter.x), Double(floorY), Double(placementBaseCenter.z)))
                let probeInst = RoomObjectInstance(
                    assetId: "probe",
                    name: placementTargetName,
                    roomId: activeRoomId,
                    xMeters: probeRoom.x,
                    yMeters: 0,
                    zMeters: probeRoom.z,
                    yawRadians: Double(placementYawRadians) + roomFromAR.yawRadians,
                    widthMeters: effDims.width,
                    heightMeters: effDims.height,
                    depthMeters: effDims.depth
                )
                let activeDesign =
                    roomDocument.designLayouts.first { $0.id == roomDocument.activeLayoutId }?.instances ?? []
                let candidates = (roomDocument.measuredInstances + activeDesign).filter { $0.roomId == activeRoomId }
                let roomCeiling =
                    roomDocument.rooms.first { $0.id == activeRoomId }?.heightMeters ?? 2.60
                let grav = PlacementGravityEngine.resolveGravityElevation(
                    for: probeInst,
                    among: candidates,
                    floorY: 0.0,
                    ceilingY: roomCeiling,
                    mode: .stackOnSupport
                )
                if grav.isStackedOnFurniture {
                    let arTopY = floorY + Float(grav.yMeters)
                    if arTopY > bestSupportY + 0.01 {
                        bestSupportY = arTopY
                        supportName = grav.supportName
                    }
                }
            }

            placementBaseCenter.y = bestSupportY - minYOff
            let elevCM = max(0.0, (bestSupportY - floorY) * 100.0)
            placementSupportLabel =
                elevCM >= 4.0
                ? String(format: "叠放于「%@」顶面 (离地 %.0fcm)", supportName, elevCM)
                : "\(placementFloorFace.displayName) · 离地 0cm"

        case .wallMounted:
            if snapToWallIfApplicable {
                _ = snapPlacementToNearestLiDARWall(keepOnFloor: false)
            }
            let clampedH = max(0.0, min(2.30, placementWallMountHeightMeters))
            placementWallMountHeightMeters = clampedH
            placementBaseCenter.y = floorY + Float(clampedH) - minYOff
            placementSupportLabel = String(format: "墙面挂装(%@) · 离地 %.2fm", placementWallFace.shortLabel, clampedH)
        }
    }

    public func setPlacementContactMode(_ mode: PlacementContactMode) {
        placementContactMode = mode
        if mode != .wallMounted {
            placementDragVerticalMode = false
        }
        if mode == .floorAndWallFlush || mode == .wallMounted {
            isPlacementAnchored = true
            _ = snapPlacementToNearestLiDARWall(keepOnFloor: mode == .floorAndWallFlush)
        } else {
            applyPlacementGravityAndContact(snapToWallIfApplicable: false)
        }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        evaluateARPlacementCollision()
        lastStatusMessage = "放置约束：\(placementSupportLabel)"
    }

    /// Snaps the selected `placementWallFace` strictly flush against the nearest real scanned LiDAR wall!
    @discardableResult
    public func snapPlacementToNearestLiDARWall(keepOnFloor: Bool = true) -> Bool {
        let floorY = detectPlacementFloorY()
        guard let wall = meshManager.findNearestVerticalWall(near: placementBaseCenter, floorY: floorY) else {
            applyPlacementGravityAndContact(snapToWallIfApplicable: false)
            lastStatusMessage = "附近 2.6m 内尚未扫到竖直墙面，请先扫过目标墙体再点贴墙"
            return false
        }
        let sc = max(0.25, min(3.0, placementScaleFactor))
        let nInD = SIMD2<Double>(Double(wall.inwardNormalXZ.x), Double(wall.inwardNormalXZ.y))
        let alignedYaw = Float(placementWallFace.alignedYaw(forWallInwardNormal: nInD))
        placementYawRadians = alignedYaw

        let qRot =
            simd_quatf(angle: placementYawRadians, axis: SIMD3<Float>(0, 1, 0))
            * simd_quatf(angle: placementPitchRadians, axis: SIMD3<Float>(1, 0, 0))
            * simd_quatf(angle: placementRollRadians, axis: SIMD3<Float>(0, 0, 1))
        let axX = qRot.act(SIMD3<Float>(1, 0, 0))
        let axY = qRot.act(SIMD3<Float>(0, 1, 0))
        let axZ = qRot.act(SIMD3<Float>(0, 0, 1))
        let hw = Float(placementWidthMeters) * 0.5 * sc
        let hh = Float(placementHeightMeters) * 0.5 * sc
        let hd = Float(placementDepthMeters) * 0.5 * sc
        let nInF = wall.inwardNormalXZ
        let projHalf =
            abs(simd_dot(SIMD2<Float>(axX.x, axX.z), nInF)) * hw
            + abs(simd_dot(SIMD2<Float>(axY.x, axY.z), nInF)) * hh
            + abs(simd_dot(SIMD2<Float>(axZ.x, axZ.z), nInF)) * hd
        let gap: Float = 0.006

        let targetBoxCenterX = wall.pointOnWall.x + nInF.x * (projHalf + gap)
        let targetBoxCenterZ = wall.pointOnWall.z + nInF.y * (projHalf + gap)
        placementBaseCenter.x = targetBoxCenterX - axY.x * hh
        placementBaseCenter.z = targetBoxCenterZ - axY.z * hh
        let minYOff = placementLowestCornerYOffset()
        if keepOnFloor {
            placementBaseCenter.y = floorY - minYOff
            placementSupportLabel = "\(placementFloorFace.displayName) + \(placementWallFace.displayName)"
        } else {
            let clampedH = max(0.0, min(2.30, placementWallMountHeightMeters))
            placementBaseCenter.y = floorY + Float(clampedH) - minYOff
            placementSupportLabel = String(format: "墙面挂装(%@) · 离地 %.2fm", placementWallFace.shortLabel, clampedH)
        }
        isPlacementAnchored = true
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        evaluateARPlacementCollision()
        lastStatusMessage = "已将「\(placementTargetName)」\(placementWallFace.displayName)对齐实测墙面 ✓"
        return true
    }

    /// Cycles which vertical face of the furniture touches the wall (`背面 → 右侧 → 正面 → 左侧`) and re-snaps flush!
    public func cyclePlacementWallFace() {
        placementWallFace = placementWallFace.nextClockwise
        if placementContactMode != .wallMounted {
            placementContactMode = .floorAndWallFlush
        }
        _ = snapPlacementToNearestLiDARWall(keepOnFloor: placementContactMode != .wallMounted)
    }

    /// Cycles which face of the furniture rests on the floor / horizontal support (`底面 / 背面 / 左侧 / 右侧 / 正面 / 顶面`).
    public func cyclePlacementFloorFace() {
        placementFloorFace = placementFloorFace.nextFace
        placement3AxisRotateMode = false
        let pr = placementFloorFace.eulerPitchRoll
        placementPitchRadians = pr.pitch
        placementRollRadians = pr.roll
        applyPlacementGravityAndContact(snapToWallIfApplicable: placementContactMode == .floorAndWallFlush)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        evaluateARPlacementCollision()
        lastStatusMessage = "已切换着地面：\(placementFloorFace.displayName)"
    }

    /// Snaps placed furniture cleanly onto the true lowest detected room floor (immune to elevated initial plane hits!).
    public func resetPlacementHeightToFloor() {
        let targetY = detectPlacementFloorY()
        if placementContactMode == .wallMounted {
            placementContactMode = .floorGravity
            placementDragVerticalMode = false
        }
        let minYOff = placementLowestCornerYOffset()
        placementBaseCenter.y = targetY - minYOff
        roomFloorYWorld = Double(targetY)
        placementSupportLabel = "\(placementFloorFace.displayName) · 离地 0cm"
        isPlacementAnchored = true
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        evaluateARPlacementCollision()
        lastStatusMessage = String(format: "已重力贴地（地面 Y=%.2fm）", targetY)
    }

    public func resetPlacementTiltAndScale() {
        placementFloorFace = .bottomNegY
        placementPitchRadians = 0
        placementRollRadians = 0
        placementScaleFactor = 1.0
        applyPlacementGravityAndContact(snapToWallIfApplicable: false)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        evaluateARPlacementCollision()
        lastStatusMessage = "已恢复底面贴地放正与 1:1 真实尺寸"
    }

    /// Handles direct 1-finger screen drag in AR Placement:
    /// - Default: slides furniture smoothly in camera-relative horizontal XZ plane while obeying gravity!
    /// - In `.wallMounted` mode when `placementDragVerticalMode` is ON: adjusts wall-mount elevation cleanly
    /// - When `placement3AxisRotateMode` is ON: tilts Pitch/Roll in 3D while keeping lowest corner grounded
    public func handleARPlacementPan(dxPoints: Float, dyPoints: Float) {
        isPlacementAnchored = true
        if placement3AxisRotateMode {
            placementYawRadians += dxPoints * 0.010
            placementPitchRadians = max(-Float.pi * 0.48, min(Float.pi * 0.48, placementPitchRadians + dyPoints * 0.010))
            applyPlacementGravityAndContact(snapToWallIfApplicable: false)
            evaluateARPlacementCollision()
            return
        }
        if placementDragVerticalMode && placementContactMode == .wallMounted {
            placementWallMountHeightMeters = max(
                0.0, min(2.30, placementWallMountHeightMeters - Double(dyPoints) * 0.0032))
            applyPlacementGravityAndContact(snapToWallIfApplicable: false)
            evaluateARPlacementCollision()
            return
        }
        // Camera-relative horizontal plane translation scaled naturally by camera distance
        let camPos = SIMD3<Float>(
            latestCameraTransform.columns.3.x, latestCameraTransform.columns.3.y, latestCameraTransform.columns.3.z)
        let dist = max(0.8, min(5.0, simd_distance(camPos, placementBaseCenter)))
        let speed = dist * 0.0022
        let camFwdRaw = SIMD3<Float>(
            -latestCameraTransform.columns.2.x, 0, -latestCameraTransform.columns.2.z)
        let camFwd = simd_length(camFwdRaw) > 1e-4 ? simd_normalize(camFwdRaw) : SIMD3<Float>(0, 0, -1)
        let camRight = simd_normalize(SIMD3<Float>(-camFwd.z, 0, camFwd.x))
        placementBaseCenter += camRight * (dxPoints * speed) + camFwd * (-dyPoints * speed)
        applyPlacementGravityAndContact(snapToWallIfApplicable: false)
        evaluateARPlacementCollision()
    }

    /// Handles direct 2-finger twist gesture in AR Placement:
    /// - Default: clean single-axis Yaw rotation around vertical Y
    /// - When `placement3AxisRotateMode` is ON: Z-axis Roll rotation
    public func handleARPlacementTwist(deltaRadians: Float) {
        isPlacementAnchored = true
        if placement3AxisRotateMode {
            placementRollRadians += deltaRadians
        } else {
            placementYawRadians -= deltaRadians
        }
        applyPlacementGravityAndContact(snapToWallIfApplicable: false)
        evaluateARPlacementCollision()
    }

    /// Handles direct 2-finger pinch gesture in AR Placement:
    /// - Default (`placementPinchScaleMode == false`): pulls object closer (spread) / pushes farther (pinch)
    ///   along horizontal camera ray so perspective "近大远小" adjusts depth while preserving 1:1 physical size!
    /// - When `placementPinchScaleMode == true`: uniformly scales `placementScaleFactor` (0.35x .. 2.5x).
    public func handleARPlacementPinch(scaleDelta: Float) {
        isPlacementAnchored = true
        if placementPinchScaleMode {
            placementScaleFactor = max(0.35, min(2.50, placementScaleFactor * scaleDelta))
        } else {
            let camPos = SIMD3<Float>(
                latestCameraTransform.columns.3.x, latestCameraTransform.columns.3.y, latestCameraTransform.columns.3.z)
            let toObjXZ = SIMD3<Float>(placementBaseCenter.x - camPos.x, 0, placementBaseCenter.z - camPos.z)
            let curDist = simd_length(toObjXZ)
            let dirXZ: SIMD3<Float>
            if curDist > 0.15 {
                dirXZ = toObjXZ / curDist
            } else {
                let fwd = SIMD3<Float>(-latestCameraTransform.columns.2.x, 0, -latestCameraTransform.columns.2.z)
                dirXZ = simd_length(fwd) > 1e-4 ? simd_normalize(fwd) : SIMD3<Float>(0, 0, -1)
            }
            // Spread (>1) pulls closer (smaller distance -> looks bigger); pinch (<1) pushes farther (looks smaller)
            let targetDist = max(0.45, min(8.0, curDist / max(0.4, min(2.5, scaleDelta))))
            placementBaseCenter.x = camPos.x + dirXZ.x * targetDist
            placementBaseCenter.z = camPos.z + dirXZ.z * targetDist
        }
        applyPlacementGravityAndContact(snapToWallIfApplicable: false)
        evaluateARPlacementCollision()
    }

    public func evaluateARPlacementCollision() {
        let sc = max(0.25, min(3.0, placementScaleFactor))
        let check = meshManager.checkOBBCollisionWithLiveMesh(
            baseCenter: placementBaseCenter,
            widthMeters: Float(placementWidthMeters),
            heightMeters: Float(placementHeightMeters),
            depthMeters: Float(placementDepthMeters),
            widthStdMeters: Float(placementWidthStdMeters),
            heightStdMeters: Float(placementHeightStdMeters),
            depthStdMeters: Float(placementDepthStdMeters),
            yawRadians: placementYawRadians,
            pitchRadians: placementPitchRadians,
            rollRadians: placementRollRadians,
            scaleFactor: sc
        )

        var combinedStatus = check.status
        var message: String
        switch check.status {
        case .fail:
            message = "✕ 会撞到实测墙体/现有家具（\(check.collidingPointCount) 处干涉）"
        case .marginalNeedsRemeasure:
            message = "⚠ 紧贴障碍物（余量 < 4cm，建议微调位置）"
        case .blockedByUnknown:
            message = "⚠ 周边尚未扫到真实 LiDAR 网格，请先扫过地面与墙面再判碰撞"
        case .pass:
            message = "✓ 空间充足，此处放得下"
        }

        // Check enabled front opening/drawer swing clearance envelope (+Z local forward) against live LiDAR obstacles!
        if placementShowSwing, placementSwingMeters > 0.02, combinedStatus != .fail {
            let qRot =
                simd_quatf(angle: placementYawRadians, axis: SIMD3<Float>(0, 1, 0))
                * simd_quatf(angle: placementPitchRadians, axis: SIMD3<Float>(1, 0, 0))
                * simd_quatf(angle: placementRollRadians, axis: SIMD3<Float>(0, 0, 1))
            let fwdZ = qRot.act(SIMD3<Float>(0, 0, 1))
            let swingOffset = Float(placementDepthMeters + placementSwingMeters) * 0.5 * sc
            let swingCheck = meshManager.checkOBBCollisionWithLiveMesh(
                baseCenter: placementBaseCenter + fwdZ * swingOffset,
                widthMeters: Float(placementWidthMeters),
                heightMeters: Float(placementHeightMeters),
                depthMeters: Float(placementSwingMeters),
                widthStdMeters: Float(placementWidthStdMeters),
                heightStdMeters: Float(placementHeightStdMeters),
                depthStdMeters: 0.015,
                yawRadians: placementYawRadians,
                pitchRadians: placementPitchRadians,
                rollRadians: placementRollRadians,
                scaleFactor: sc
            )
            if swingCheck.status == .fail || swingCheck.status == .marginalNeedsRemeasure {
                if combinedStatus == .pass {
                    combinedStatus = .marginalNeedsRemeasure
                    message = String(format: "⚠ 开门/抽屉扫掠区（%.0fcm）受阻，请留足开启空间", placementSwingMeters * Double(sc) * 100.0)
                }
            } else if swingCheck.status == .blockedByUnknown {
                if combinedStatus == .pass || combinedStatus == .marginalNeedsRemeasure {
                    combinedStatus = .blockedByUnknown
                    message = "⚠ 前方开门/抽屉扫掠区尚未扫到 LiDAR 网格，请先扫过前方空间"
                }
            }
        }

        if showVirtualSlotOverlay {
            let scaledWidthM = placementWidthMeters * Double(sc)
            let scaledWidthStdM = max(0.0005, placementWidthStdMeters * Double(sc))
            let slotStdM = max(0.0005, slotStdMM / 1000.0)
            let cov = sharedScaleCorrelation ? (0.65 * slotStdM * scaledWidthStdM) : 0.0
            let slotRes = geometryEngine.evaluateClearance1D(
                slotWidthMeters: slotWidthMM / 1000.0,
                slotStdMeters: slotStdM,
                objectWidthMeters: scaledWidthM,
                objectStdMeters: scaledWidthStdM,
                covarianceMetersSq: cov,
                requiredMarginMeters: requiredMarginMM / 1000.0,
                hasUnboundedUnknownSurface: placementHasUnboundedUnknownFace
            )
            // Combine slot 1D probabilistic clearance verdict with live 3D mesh collision verdict (strictest wins)
            func severity(_ s: FitDecisionStatus) -> Int {
                switch s {
                case .fail: return 3
                case .blockedByUnknown: return 2
                case .marginalNeedsRemeasure: return 1
                case .pass: return 0
                }
            }
            if severity(slotRes.decision) > severity(combinedStatus) {
                combinedStatus = slotRes.decision
                switch slotRes.decision {
                case .fail:
                    message = String(
                        format: "✕ 凹槽确定放不下（余量 %+.0f±%.0fmm · P=%.0f%%）",
                        slotRes.expectedClearanceMeters * 1000.0, slotRes.clearanceStdDevMeters * 1000.0, slotRes.passProbability * 100.0)
                case .blockedByUnknown:
                    message = "⚠ 物体含未观测面，凹槽拟合已阻断"
                case .marginalNeedsRemeasure:
                    message = String(
                        format: "⚠ 凹槽临界不确定（余量 %+.0f±%.0fmm · P=%.0f%%）",
                        slotRes.expectedClearanceMeters * 1000.0, slotRes.clearanceStdDevMeters * 1000.0, slotRes.passProbability * 100.0)
                case .pass:
                    break
                }
            }
        }
        if placementHasUnboundedUnknownFace && combinedStatus != .fail {
            combinedStatus = .blockedByUnknown
            message = "⚠ 物体含未观测面，无法给出确定可行结论（请先补拍或确认背面假设）"
        }
        placementCollisionStatus = combinedStatus
        placementCollisionMessage = message
    }

    /// Anchors the room transform's vertical origin before the first measured object or AR design placement
    /// is saved when no room shell has been measured yet, preventing negative AR floor Y values from clamping to 0
    /// and later floating above the floor after `autoMeasureRoomShellFromLiDAR()` rebasing.
    private func ensureRoomFloorFrameEstablished(nearARBase baseAR: SIMD3<Double>) {
        let activeRoomId = roomDocument.activeRoomId
        let hasMeasured = roomDocument.measuredInstances.contains { $0.roomId == activeRoomId }
        let hasDesign = roomDocument.designLayouts.contains { layout in
            layout.instances.contains { $0.roomId == activeRoomId }
        }
        guard !hasEstablishedRoomFloorFrame, !hasMeasured, !hasDesign, !hasPreSessionData(inRoomId: activeRoomId) else {
            return
        }
        let initialFloorY =
            meshManager.estimateNearestFloorY(
                near: SIMD3<Float>(Float(baseAR.x), Float(baseAR.y), Float(baseAR.z))
            ).map(Double.init) ?? baseAR.y
        arFromRoomTransform.ty = initialFloorY
        roomFloorYWorld = initialFloorY
        hasEstablishedRoomFloorFrame = true
        arFromRoomByRoomId[activeRoomId] = arFromRoomTransform
        establishedFloorFrameRoomIds.insert(activeRoomId)
    }

    public func savePlacedFurnitureToDesignLayout() {
        let pr = placementFloorFace.eulerPitchRoll
        let hasArbitraryTilt =
            abs(placementPitchRadians - pr.pitch) > 0.03 || abs(placementRollRadians - pr.roll) > 0.03
        if hasArbitraryTilt {
            lastStatusMessage = "当前排布方案仅支持正交贴地姿态，请先点「放正」或选定贴地面后再存入方案"
            return
        }
        let sc = Double(max(0.25, min(3.0, placementScaleFactor)))
        let effDims = placementFloorFace.effectiveDimensions(
            width: placementWidthMeters * sc,
            height: placementHeightMeters * sc,
            depth: placementDepthMeters * sc
        )
        let effStds = placementFloorFace.effectiveDimensions(
            width: placementWidthStdMeters * sc,
            height: placementHeightStdMeters * sc,
            depth: placementDepthStdMeters * sc
        )
        // Compute exact world-space horizontal center & lowest grounded base Y of the oriented furniture!
        let qRot =
            simd_quatf(angle: placementYawRadians, axis: SIMD3<Float>(0, 1, 0))
            * simd_quatf(angle: placementPitchRadians, axis: SIMD3<Float>(1, 0, 0))
            * simd_quatf(angle: placementRollRadians, axis: SIMD3<Float>(0, 0, 1))
        let axY = qRot.act(SIMD3<Float>(0, 1, 0))
        let centerAR = placementBaseCenter + axY * (Float(placementHeightMeters * sc) * 0.5)
        let lowestYAR = placementBaseCenter.y + placementLowestCornerYOffset()
        let baseAR = SIMD3<Double>(Double(centerAR.x), Double(lowestYAR), Double(centerAR.z))

        ensureRoomFloorFrameEstablished(nearARBase: baseAR)
        let roomFromAR = arFromRoomTransform.inverted()
        let roomPt = roomFromAR.apply(to: baseAR)
        let yawRoom = Double(placementYawRadians) + roomFromAR.yawRadians
        let elevationY =
            (placementContactMode == .floorGravity || placementContactMode == .floorAndWallFlush)
            ? 0.0
            : max(0.0, roomPt.y)

        let inst = RoomObjectInstance(
            assetId: selectedAssetForFitId ?? UUID().uuidString,
            name: placementTargetName,
            roomId: roomDocument.activeRoomId,
            rigidity: placementRigidity,
            surfaceOpticalKind: placementOpticalKind,
            xMeters: roomPt.x,
            yMeters: elevationY,
            zMeters: roomPt.z,
            yawRadians: yawRoom,
            widthMeters: effDims.width,
            heightMeters: effDims.height,
            depthMeters: effDims.depth,
            widthStdMeters: effStds.width,
            heightStdMeters: effStds.height,
            depthStdMeters: effStds.depth,
            depthObserved: placementDepthObserved,
            hasUnboundedUnknownFace: placementHasUnboundedUnknownFace,
            swingClearanceMeters: placementSwingMeters * sc,
            swingOpenEnabled: placementShowSwing && placementFloorFace == .bottomNegY,
            contactMode: placementContactMode,
            wallContactFace: placementWallFace
        )
        if let idx = roomDocument.designLayouts.firstIndex(where: { $0.id == roomDocument.activeLayoutId }) {
            roomDocument.designLayouts[idx].instances.append(inst)
            currentSessionCreatedInstanceIds.insert(inst.id)
            saveRoomDocument()
            UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
            lastStatusMessage = "已将「\(placementTargetName)」存入虚拟房间排布方案 ✓"
        }
    }

    private func buildCurrentARPlacementGhost(renderer: MetalOverlayRenderer?) -> ARPlacementGhostState? {
        guard appScanMode == .arPlacement else { return nil }
        if placementDisplayStyle != .wireframe,
            let renderer,
            let baked = placementBakedTextures,
            uploadedPlacementTextureVersion != placementTextureVersion
        {
            placementMetalTextures = SurfaceTextureBaker.makeMetalTextures(from: baked, renderer: renderer)
            uploadedPlacementTextureVersion = placementTextureVersion
        }
        return ARPlacementGhostState(
            baseCenterWorld: placementBaseCenter,
            widthMeters: Float(placementWidthMeters),
            heightMeters: Float(placementHeightMeters),
            depthMeters: Float(placementDepthMeters),
            widthStdMeters: Float(placementWidthStdMeters),
            depthStdMeters: Float(placementDepthStdMeters),
            yawRadians: placementYawRadians,
            pitchRadians: placementPitchRadians,
            rollRadians: placementRollRadians,
            scaleFactor: placementScaleFactor,
            isAnchored: isPlacementAnchored,
            collisionStatus: placementCollisionStatus,
            swingClearanceMeters: Float(placementSwingMeters),
            showSwingArc: placementShowSwing,
            slotWidthMeters: showVirtualSlotOverlay ? Float(slotWidthMM / 1000.0) : nil,
            displayStyle: placementDisplayStyle,
            faceTextures: placementMetalTextures
        )
    }

    // MARK: - Live Metal Render Snapshot

    public func startVirtualSlotFit(forAssetId id: String) {
        selectedAssetForFitId = id
        showVirtualSlotOverlay = true
        let assetHeight = libraryAssets.first(where: { $0.id == id })?.primitive.heightMeters ?? 0.6
        let pose = defaultCurrentSessionPlacement(forHeightMeters: assetHeight)
        libraryFitPlacementCenter = pose.center
        libraryFitPlacementYaw = pose.yaw
        lastStatusMessage = "已将库资产放置在当前镜头前方 — 可用 4-DoF 微调位置"
    }

    private func defaultCurrentSessionPlacement(forHeightMeters heightMeters: Double) -> (center: SIMD3<Double>, yaw: Double) {
        if isSimulatorDemoMode {
            return (SIMD3<Double>(0, 0, -1.2), 0.0)
        }
        let camPos = currentCameraWorldPosition()
        let fwd = SIMD3<Double>(
            Double(-latestCameraTransform.columns.2.x),
            0.0,
            Double(-latestCameraTransform.columns.2.z)
        )
        let horizLen = simd_length(fwd)
        let fwdUnit = horizLen > 1e-4 ? (fwd / horizLen) : SIMD3<Double>(0, 0, -1)
        let center: SIMD3<Double>
        if let ret = surfaceReticle {
            center = SIMD3<Double>(
                Double(ret.worldPosition.x),
                Double(ret.worldPosition.y) + 0.5 * max(0.02, heightMeters),
                Double(ret.worldPosition.z)
            )
        } else {
            center = SIMD3<Double>(camPos.x + fwdUnit.x * 1.25, camPos.y - 0.15, camPos.z + fwdUnit.z * 1.25)
        }
        let yawFacingCamera = atan2(camPos.x - center.x, camPos.z - center.z)
        return (center, yawFacingCamera)
    }

    private func rebaseAssetForCurrentSession(
        _ asset: PersonalObjectAsset
    ) -> (primitive: PrimitiveBoxState, shape: FittedShapeState?) {
        let fallback = defaultCurrentSessionPlacement(forHeightMeters: asset.primitive.heightMeters)
        let targetCenter = libraryFitPlacementCenter ?? fallback.center
        let targetYaw = libraryFitPlacementYaw ?? fallback.yaw
        if libraryFitPlacementCenter == nil {
            libraryFitPlacementCenter = targetCenter
            libraryFitPlacementYaw = targetYaw
        }

        var prim = asset.primitive
        let oldYaw = prim.yawRadians
        prim.centerX = targetCenter.x
        prim.centerY = targetCenter.y
        prim.centerZ = targetCenter.z
        prim.yawRadians = targetYaw

        guard var shape = asset.fittedShape, shape.initialized else {
            return (prim, nil)
        }
        shape.boxState = prim
        shape.centerX = targetCenter.x
        shape.centerY = targetCenter.y
        shape.centerZ = targetCenter.z
        shape.yawRadians = targetYaw
        let dYaw = Float(targetYaw - oldYaw)
        if abs(dYaw) > 1e-5 {
            let qY = simd_quatf(angle: dYaw, axis: SIMD3<Float>(0, 1, 0))
            let rotU = simd_normalize(qY.act(shape.planeAxisUWorld))
            let rotV = simd_normalize(qY.act(shape.planeAxisVWorld))
            let rotN = simd_normalize(qY.act(shape.planeNormalWorld))
            shape.planeAxisUX = Double(rotU.x)
            shape.planeAxisUY = Double(rotU.y)
            shape.planeAxisUZ = Double(rotU.z)
            shape.planeAxisVX = Double(rotV.x)
            shape.planeAxisVY = Double(rotV.y)
            shape.planeAxisVZ = Double(rotV.z)
            shape.planeNormalX = Double(rotN.x)
            shape.planeNormalY = Double(rotN.y)
            shape.planeNormalZ = Double(rotN.z)
        }
        return (prim, shape)
    }

    private func resolvedRenderTarget() -> (primitive: PrimitiveBoxState?, shape: FittedShapeState?) {
        guard appScanMode == .singleObject else { return (nil, nil) }
        if showVirtualSlotOverlay,
            let selId = selectedAssetForFitId,
            let asset = libraryAssets.first(where: { $0.id == selId })
        {
            return rebaseAssetForCurrentSession(asset)
        }
        return (hasValidSelection ? activePrimitive : nil, hasValidSelection ? activeShape : nil)
    }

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
            let renderTarget = resolvedRenderTarget()
            let liveGeom = PrimitiveOverlayGeometryBuilder.build(
                primitive: renderTarget.primitive,
                fittedShape: renderTarget.shape,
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
                roomContextInstances: showRoomContextOverlay
                    ? roomDocument.measuredInstances.filter { $0.roomId == roomDocument.activeRoomId } : [],
                arSessionFromRoomTransform: arFromRoomTransform,
                roomShellPreview: appScanMode == .fullRoom ? liveRoomShellPreview : nil,
                arPlacementGhost: buildCurrentARPlacementGhost(renderer: renderer)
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
        let renderTarget = resolvedRenderTarget()
        let liveGeom = PrimitiveOverlayGeometryBuilder.build(
            primitive: renderTarget.primitive,
            fittedShape: renderTarget.shape,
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
            roomContextInstances: showRoomContextOverlay
                ? roomDocument.measuredInstances.filter { $0.roomId == roomDocument.activeRoomId } : [],
            arSessionFromRoomTransform: arFromRoomTransform,
            roomShellPreview: appScanMode == .fullRoom ? liveRoomShellPreview : nil,
            arPlacementGhost: buildCurrentARPlacementGhost(renderer: renderer)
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
            if self.hasValidSelection && self.workflowStage != .completed && !self.is4DoFAlignMode {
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
            if self.hasValidSelection && self.workflowStage != .completed && !self.is4DoFAlignMode {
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
        let depthBox = frame.sceneDepth.map { UncheckedPixelBufferBox(buffer: $0.depthMap) }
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
        let didRunReticleLookup = (Int(frameTs * 60.0) % 2 == 0)
        let centerRaycastHit: (pos: SIMD3<Float>, normal: SIMD3<Float>, isPlane: Bool, label: String, dist: Double)? =
            didRunReticleLookup ? Self.computeCenterReticleHit(session: session, frame: frame) : nil

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.currentPixelBuffer = pbBox.buffer
            self.currentDepthMap = depthBox?.buffer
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

            if didRunReticleLookup {
                if let hit = centerRaycastHit {
                    self.surfaceReticle = SurfaceReticleState(
                        worldPosition: hit.pos,
                        worldNormal: hit.normal,
                        isSnappedToPlane: hit.isPlane,
                        radiusMeters: self.targetScalePreset.reticleRadiusMeters
                    )
                    self.reticleDistanceMeters = hit.dist
                    self.reticleSurfaceLabel = hit.label
                } else {
                    // Invalidate stale surface hit when an actual lookup misses so brush/corners never use old coords.
                    self.surfaceReticle = nil
                    self.reticleDistanceMeters = nil
                    self.reticleSurfaceLabel = "寻找真实表面..."
                }
            }

            // Continuous spray-painting at ~30 Hz while holding the Brush Paint button!
            if self.appScanMode == .singleObject && self.isBrushPaintingActive && self.frameCounter % 2 == 0 {
                self.applyBrushSampleAtCurrentReticle()
            }

            // Cache diverse multi-view RGB+Depth keyframes at ~5 Hz during painting/refinement (36 aim+azimuth bins!)
            if self.appScanMode == .singleObject && (self.isBrushPaintingActive || self.hasValidSelection) && self.frameCounter % 12 == 0 {
                self.captureTextureKeyframeNow(force: false)
            }

            // Live Full-Room Shell estimation refresh (~4 Hz) + opening brush sampling (~30 Hz)
            if self.appScanMode == .fullRoom {
                if self.isOpeningBrushActive && self.frameCounter % 2 == 0 {
                    self.sampleOpeningBrushAtReticle()
                }
                if self.frameCounter % 15 == 0 {
                    self.refreshLiveRoomShellEstimate()
                }
            }

            // Live AR Placement reticle tracking & real-time LiDAR obstacle collision check (~10 Hz)
            if self.appScanMode == .arPlacement {
                if !self.isPlacementAnchored, let hit = self.surfaceReticle {
                    self.placementBaseCenter.x = hit.worldPosition.x
                    self.placementBaseCenter.z = hit.worldPosition.z
                    self.applyPlacementGravityAndContact(snapToWallIfApplicable: false)
                }
                if self.frameCounter % 6 == 0 {
                    self.evaluateARPlacementCollision()
                }
            }

            // Auto-capture keyframes during Step 2 (Refine) ONLY when the selected target projects inside
            // the live camera ROI and has valid current-frame surface depth!
            if self.appScanMode == .singleObject, self.workflowStage == .refine, !self.is4DoFAlignMode,
                let prim = self.activePrimitive, prim.initialized
            {
                if self.frameCounter % 3 == 0 {
                    let (_, _, gyroMag) = self.imuRecorder.snapshot()
                    let camPos = SIMD3<Double>(
                        Double(camTransform.columns.3.x), Double(camTransform.columns.3.y), Double(camTransform.columns.3.z))
                    let clip =
                        (proj * portraitView)
                        * SIMD4<Float>(
                            Float(prim.centerWorld.x), Float(prim.centerWorld.y), Float(prim.centerWorld.z), 1.0)
                    let targetInROI =
                        clip.w > 0.18 && abs(clip.x / clip.w) <= 0.72 && abs(clip.y / clip.w) <= 0.72
                    let hasLiveTargetDepth = targetInROI && (self.reticleDistanceMeters != nil)
                    let eval = self.autoCaptureSM.evaluate(
                        enabled: self.autoCaptureEnabled,
                        timestamp: frameTs,
                        sharpnessScore: self.roiSharpness,
                        gyroMagnitudeRadPerSec: gyroMag,
                        cameraPos: camPos,
                        targetCenter: prim.centerWorld,
                        hasValidDepthInROI: hasLiveTargetDepth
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

        // 0. Measure foreground center LiDAR depth first so background walls NEVER override a nearer foreground object!
        var lidarHit: (pos: SIMD3<Float>, normal: SIMD3<Float>, dist: Double)?
        if let depthMap = frame.sceneDepth?.depthMap {
            CVPixelBufferLockBaseAddress(depthMap, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }
            let dW = CVPixelBufferGetWidth(depthMap)
            let dH = CVPixelBufferGetHeight(depthMap)
            let dRow = CVPixelBufferGetBytesPerRow(depthMap)
            if let base = CVPixelBufferGetBaseAddress(depthMap) {
                let z = base.advanced(by: (dH / 2) * dRow).assumingMemoryBound(to: Float.self)[dW / 2]
                if z.isFinite && z >= 0.18 && z <= 4.0 {
                    lidarHit = (camOrigin + camForward * z, -camForward, Double(z))
                }
            }
        }

        // 1. Prefer ARKit detected plane geometry ONLY when it agrees with (or is no farther than +8cm behind) nearest LiDAR depth
        let planeQuery = ARRaycastQuery(origin: camOrigin, direction: camForward, allowing: .existingPlaneGeometry, alignment: .any)
        if let hit = session.raycast(planeQuery).first {
            let t = hit.worldTransform
            let pos = SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z)
            let dist = Double(simd_distance(camOrigin, pos))
            if lidarHit == nil || dist <= lidarHit!.dist + 0.08 {
                let normal = simd_normalize(SIMD3<Float>(t.columns.1.x, t.columns.1.y, t.columns.1.z))
                let label = abs(normal.y) > 0.75 ? "Horizontal Plane" : "Vertical Plane"
                return (pos, normal, true, label, dist)
            }
        }

        // 2. Fallback to ARKit estimated plane (only if not behind nearer foreground LiDAR surface)
        let estQuery = ARRaycastQuery(origin: camOrigin, direction: camForward, allowing: .estimatedPlane, alignment: .any)
        if let hit = session.raycast(estQuery).first {
            let t = hit.worldTransform
            let pos = SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z)
            let dist = Double(simd_distance(camOrigin, pos))
            if lidarHit == nil || dist <= lidarHit!.dist + 0.08 {
                let normal = simd_normalize(SIMD3<Float>(t.columns.1.x, t.columns.1.y, t.columns.1.z))
                let label = abs(normal.y) > 0.75 ? "Estimated Horizontal" : "Estimated Surface"
                return (pos, normal, false, label, dist)
            }
        }

        // 3. Return nearest measured foreground LiDAR surface
        if let lidarHit {
            return (lidarHit.pos, lidarHit.normal, false, "LiDAR Surface", lidarHit.dist)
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

            var selectedPointsBlobId: String?
            if latestROIPointsDouble.count >= 8 {
                var flatXYZ: [Float] = []
                flatXYZ.reserveCapacity(latestROIPointsDouble.count * 3)
                for p in latestROIPointsDouble {
                    flatXYZ.append(Float(p.x))
                    flatXYZ.append(Float(p.y))
                    flatXYZ.append(Float(p.z))
                }
                let selBlock = AlignedBinaryBlock.encodeFloat32Depth(
                    width: 3, height: latestROIPointsDouble.count, values: flatXYZ)
                let selBlob = try writer.writeBlob(
                    data: selBlock, kind: "selected_points_f32", encoding: "rtbin-f32", fileExtension: "rtbin")
                selectedPointsBlobId = selBlob.id
            }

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
                imuBlobId: imuBlobId,
                selectedPointsBlobId: selectedPointsBlobId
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
