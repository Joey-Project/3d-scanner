import Foundation
import RoomTwinGeometryCxx
import simd

public struct Pose4DoFResult: Sendable, Equatable {
    public var translation: SIMD3<Double>
    public var yawRadians: Double

    public init(translation: SIMD3<Double>, yawRadians: Double) {
        self.translation = translation
        self.yawRadians = yawRadians
    }
}

public struct FitAssessmentResult: Sendable, Equatable {
    public var decision: FitDecisionStatus
    public var expectedClearanceMeters: Double
    public var clearanceStdDevMeters: Double
    public var passProbability: Double
    public var dominantVarianceShareSlot: Double
}

public enum PrimitiveFace: Int, Codable, CaseIterable, Sendable {
    case rightPosX = 0
    case leftNegX = 1
    case topPosY = 2
    case bottomNegY = 3
    case frontPosZ = 4
    case backNegZ = 5

    public var displayName: String {
        switch self {
        case .rightPosX: return "Right (+X)"
        case .leftNegX: return "Left (-X)"
        case .topPosY: return "Top (+Y)"
        case .bottomNegY: return "Bottom (-Y)"
        case .frontPosZ: return "Front (+Z)"
        case .backNegZ: return "Back (-Z)"
        }
    }
}

public enum FaceHypothesisKind: String, Codable, CaseIterable, Sendable {
    case flatDefault
    case recessed
    case protruding
    case unboundedUnknown

    public var displayName: String {
        switch self {
        case .flatDefault: return "Flat (Default)"
        case .recessed: return "Recessed"
        case .protruding: return "Protruding"
        case .unboundedUnknown: return "Unknown (Block Fit)"
        }
    }
}

public struct PrimitiveFaceState: Codable, Sendable, Equatable {
    public var face: PrimitiveFace
    public var observability: ObservabilitySource
    public var hypothesis: FaceHypothesisKind
    public var coordinateMeters: Double
    public var stdDevMeters: Double
    public var hypothesisOffsetMeters: Double
    public var observationCount: Int

    public init(
        face: PrimitiveFace,
        observability: ObservabilitySource,
        hypothesis: FaceHypothesisKind,
        coordinateMeters: Double,
        stdDevMeters: Double,
        hypothesisOffsetMeters: Double,
        observationCount: Int
    ) {
        self.face = face
        self.observability = observability
        self.hypothesis = hypothesis
        self.coordinateMeters = coordinateMeters
        self.stdDevMeters = stdDevMeters
        self.hypothesisOffsetMeters = hypothesisOffsetMeters
        self.observationCount = observationCount
    }
}

public enum FittedShapeKind: String, Codable, CaseIterable, Sendable {
    case auto
    case planar
    case box
    case cylinder
    case freeform

    public var displayName: String {
        switch self {
        case .auto: return "Auto"
        case .planar: return "Plane"
        case .box: return "Box"
        case .cylinder: return "Cylinder"
        case .freeform: return "Freeform"
        }
    }
}

public struct FittedShapeState: Codable, Sendable, Equatable {
    public var initialized: Bool
    public var requestedKind: FittedShapeKind
    public var detectedKind: FittedShapeKind
    public var centerX: Double
    public var centerY: Double
    public var centerZ: Double
    public var yawRadians: Double

    public var planeNormalX: Double
    public var planeNormalY: Double
    public var planeNormalZ: Double
    public var planeAxisUX: Double
    public var planeAxisUY: Double
    public var planeAxisUZ: Double
    public var planeAxisVX: Double
    public var planeAxisVY: Double
    public var planeAxisVZ: Double
    public var planeWidthMeters: Double
    public var planeHeightMeters: Double
    public var planeWidthStdMeters: Double
    public var planeHeightStdMeters: Double
    public var planeThicknessMeters: Double
    public var planeRmsMeters: Double

    public var cylinderRadiusMeters: Double
    public var cylinderRadiusStdMeters: Double
    public var cylinderHeightMeters: Double
    public var cylinderHeightStdMeters: Double
    public var cylinderCircularityRmsMeters: Double

    public var widthMeters: Double
    public var heightMeters: Double
    public var depthMeters: Double
    public var widthStdMeters: Double
    public var heightStdMeters: Double
    public var depthStdMeters: Double
    public var depthObserved: Bool
    public var samplePointCount: Int
    public var boxPerimeterRmsMeters: Double
    public var hasUnboundedUnknownFace: Bool
    public var boxState: PrimitiveBoxState

    public var centerWorld: SIMD3<Double> { SIMD3<Double>(centerX, centerY, centerZ) }
    public var planeNormalWorld: SIMD3<Float> { SIMD3<Float>(Float(planeNormalX), Float(planeNormalY), Float(planeNormalZ)) }
    public var planeAxisUWorld: SIMD3<Float> { SIMD3<Float>(Float(planeAxisUX), Float(planeAxisUY), Float(planeAxisUZ)) }
    public var planeAxisVWorld: SIMD3<Float> { SIMD3<Float>(Float(planeAxisVX), Float(planeAxisVY), Float(planeAxisVZ)) }

    public var summaryReadoutMM: String {
        switch detectedKind {
        case .planar:
            return String(
                format: "平面 · %.0f±%.0f × %.0f±%.0f mm · 深度未测 (RMS %.1fmm)",
                planeWidthMeters * 1000, planeWidthStdMeters * 1000,
                planeHeightMeters * 1000, planeHeightStdMeters * 1000,
                planeRmsMeters * 1000
            )
        case .cylinder:
            return String(
                format: "圆柱 · Ø%.0f±%.0f × 高 %.0f±%.0f mm (RMS %.1fmm)",
                cylinderRadiusMeters * 2000, cylinderRadiusStdMeters * 2000,
                cylinderHeightMeters * 1000, cylinderHeightStdMeters * 1000,
                cylinderCircularityRmsMeters * 1000
            )
        case .box, .auto:
            if !depthObserved {
                return String(
                    format: "单面 · 宽 %.0f±%.0f · 高 %.0f±%.0f · 深 未测 mm",
                    widthMeters * 1000, widthStdMeters * 1000,
                    heightMeters * 1000, heightStdMeters * 1000
                )
            }
            return String(
                format: "盒体 · 宽 %.0f±%.0f · 高 %.0f±%.0f · 深 %.0f±%.0f mm",
                widthMeters * 1000, widthStdMeters * 1000,
                heightMeters * 1000, heightStdMeters * 1000,
                depthMeters * 1000, depthStdMeters * 1000
            )
        case .freeform:
            if !depthObserved {
                return String(
                    format: "自由表面 · %.0f × %.0f mm · 深度未测",
                    widthMeters * 1000, heightMeters * 1000
                )
            }
            return String(
                format: "自由曲面 · %.0f × %.0f × %.0f mm (±%.0fmm)",
                widthMeters * 1000, heightMeters * 1000, depthMeters * 1000,
                max(widthStdMeters, depthStdMeters) * 1000
            )
        }
    }
}

public struct FactorGraphFaceInput: Sendable, Equatable {
    public var face: PrimitiveFace
    public var measuredCoordMeters: Double
    public var stdDevMeters: Double
    public var huberDeltaMeters: Double

    public init(face: PrimitiveFace, measuredCoordMeters: Double, stdDevMeters: Double = 0.015, huberDeltaMeters: Double = 0.025) {
        self.face = face
        self.measuredCoordMeters = measuredCoordMeters
        self.stdDevMeters = stdDevMeters
        self.huberDeltaMeters = huberDeltaMeters
    }
}

public struct FactorGraphLengthInput: Sendable, Equatable {
    public var axis: Int
    public var measuredLengthMeters: Double
    public var stdDevMeters: Double

    public init(axis: Int, measuredLengthMeters: Double, stdDevMeters: Double = 0.0015) {
        self.axis = axis
        self.measuredLengthMeters = measuredLengthMeters
        self.stdDevMeters = stdDevMeters
    }
}

public struct FactorGraphScaleInput: Sendable, Equatable {
    public var measuredScale: Double
    public var relativeStdDev: Double
    public var provenanceRootHash: Int32

    public init(measuredScale: Double, relativeStdDev: Double = 0.005, provenanceRootHash: Int32 = 0) {
        self.measuredScale = measuredScale
        self.relativeStdDev = relativeStdDev
        self.provenanceRootHash = provenanceRootHash
    }
}

public struct FactorGraphSolveReportResult: Sendable, Equatable {
    public var converged: Bool
    public var iterations: Int
    public var initialCost: Double
    public var finalCost: Double
    public var estimatedScale: Double
    public var scaleStdDev: Double
    public var widthMeters: Double
    public var heightMeters: Double
    public var depthMeters: Double
    public var widthStdMeters: Double
    public var heightStdMeters: Double
    public var depthStdMeters: Double
    public var covWidthHeightMetersSq: Double
    public var covWidthDepthMetersSq: Double
    public var outlierCount: Int
}

public struct FlatnessAssessmentResult: Sendable, Equatable {
    public var sampleCount: Int
    public var maxProtrusionMeters: Double
    public var maxRecessMeters: Double
    public var rmsMeters: Double
    public var hasSignificantBump: Bool
}

public struct PrimitiveBoxState: Codable, Sendable, Equatable {
    public var initialized: Bool
    public var centerX: Double
    public var centerY: Double
    public var centerZ: Double
    public var yawRadians: Double
    public var widthMeters: Double
    public var heightMeters: Double
    public var depthMeters: Double
    public var widthStdMeters: Double
    public var heightStdMeters: Double
    public var depthStdMeters: Double
    public var fusedFrameCount: Int
    public var distinctViewBins: Int
    public var hasUnboundedUnknownFace: Bool
    public var appliedScaleFactor: Double
    public var scaleProvenanceHash: Int32
    public var faces: [PrimitiveFaceState]

    public var centerWorld: SIMD3<Double> {
        SIMD3<Double>(centerX, centerY, centerZ)
    }
}

/// Thread-safe Swift wrapper around the C++20 Pimpl geometry facade.
public final class GeometryEngineBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var facade: roomtwin.geometry.RoomTwinEngineFacade

    public init() {
        self.facade = roomtwin.geometry.RoomTwinEngineFacade.create()
    }

    public func setGravityCorrectionMode(_ enabled: Bool) {
        lock.lock()
        defer { lock.unlock() }
        facade.setGravityCorrectionMode(enabled)
    }

    public func applyGravityManualDelta(pitchRadians: Double, rollRadians: Double) {
        lock.lock()
        defer { lock.unlock() }
        facade.applyGravityManualDelta(pitchRadians, rollRadians)
    }

    public func setGravityManualOffsets(pitchRadians: Double, rollRadians: Double) {
        lock.lock()
        defer { lock.unlock() }
        facade.setGravityManualOffsets(pitchRadians, rollRadians)
    }

    public func resetGravityOffsets() {
        lock.lock()
        defer { lock.unlock() }
        facade.resetGravityOffsets()
    }

    public func gravityCalibrationRecord(note: String? = nil) -> GravityCalibrationRecord {
        lock.lock()
        defer { lock.unlock() }
        let state = facade.gravityState()
        return GravityCalibrationRecord(
            correctionModeEnabled: state.correctionModeEnabled,
            pitchOffsetRadians: state.pitchOffsetRadians,
            rollOffsetRadians: state.rollOffsetRadians,
            referenceNote: note
        )
    }

    public func computeLevelingQuaternion(measuredGravityDown: SIMD3<Double>) -> simd_quatd {
        lock.lock()
        defer { lock.unlock() }
        let g = roomtwin.geometry.Vec3d(x: measuredGravityDown.x, y: measuredGravityDown.y, z: measuredGravityDown.z)
        let q = facade.computeLevelingQuaternion(g)
        return simd_quatd(ix: q.x, iy: q.y, iz: q.z, r: q.w)
    }

    public func projectTo4DoF(position: SIMD3<Double>, orientation: simd_quatd) -> Pose4DoFResult {
        lock.lock()
        defer { lock.unlock() }
        let p = roomtwin.geometry.Vec3d(x: position.x, y: position.y, z: position.z)
        let q = roomtwin.geometry.Quatd(x: orientation.imag.x, y: orientation.imag.y, z: orientation.imag.z, w: orientation.real)
        let out = facade.projectTo4DoF(p, q)
        return Pose4DoFResult(translation: SIMD3<Double>(out.tx, out.ty, out.tz), yawRadians: out.yawRadians)
    }

    public func evaluateClearance1D(
        slotWidthMeters: Double,
        slotStdMeters: Double,
        objectWidthMeters: Double,
        objectStdMeters: Double,
        covarianceMetersSq: Double = 0,
        requiredMarginMeters: Double = 0.002,
        hasUnboundedUnknownSurface: Bool = false,
        passThresholdProbability: Double = 0.99
    ) -> FitAssessmentResult {
        lock.lock()
        defer { lock.unlock() }
        let out = facade.evaluateClearance1D(
            slotWidthMeters,
            slotStdMeters,
            objectWidthMeters,
            objectStdMeters,
            covarianceMetersSq,
            requiredMarginMeters,
            hasUnboundedUnknownSurface,
            passThresholdProbability
        )
        let status: FitDecisionStatus
        switch out.decision {
        case .Pass:
            status = .pass
        case .Fail:
            status = .fail
        case .MarginalNeedsRemeasure:
            status = .marginalNeedsRemeasure
        case .BlockedByUnknown:
            status = .blockedByUnknown
        @unknown default:
            status = .blockedByUnknown
        }
        return FitAssessmentResult(
            decision: status,
            expectedClearanceMeters: out.expectedClearanceMeters,
            clearanceStdDevMeters: out.clearanceStdDevMeters,
            passProbability: out.passProbability,
            dominantVarianceShareSlot: out.dominantVarianceShareSlot
        )
    }

    // MARK: - S1 Incremental Primitive Fusion

    public func resetActivePrimitive() {
        lock.lock()
        defer { lock.unlock() }
        facade.resetActivePrimitive()
    }

    public func initializeActivePrimitive(centerWorld: SIMD3<Double>, yawRadians: Double, extentsMeters: SIMD3<Double>) {
        lock.lock()
        defer { lock.unlock() }
        let c = roomtwin.geometry.Vec3d(x: centerWorld.x, y: centerWorld.y, z: centerWorld.z)
        let e = roomtwin.geometry.Vec3d(x: extentsMeters.x, y: extentsMeters.y, z: extentsMeters.z)
        facade.initializeActivePrimitive(c, yawRadians, e)
    }

    @discardableResult
    public func ingestDepthPoints(
        _ worldPoints: [SIMD3<Double>],
        cameraWorldPos: SIMD3<Double>,
        depthNoiseMeters: Double = 0.015
    ) -> PrimitiveBoxState {
        lock.lock()
        defer { lock.unlock() }
        let cxxPoints = worldPoints.map { roomtwin.geometry.Vec3d(x: $0.x, y: $0.y, z: $0.z) }
        let cam = roomtwin.geometry.Vec3d(x: cameraWorldPos.x, y: cameraWorldPos.y, z: cameraWorldPos.z)
        let snap = cxxPoints.withUnsafeBufferPointer { buf in
            facade.ingestDepthPoints(buf.baseAddress, Int32(buf.count), cam, depthNoiseMeters)
        }
        return Self.convertSnapshot(snap)
    }

    @discardableResult
    public func applyManualDimension(axis: Int, measuredMeters: Double, instrumentStdMeters: Double = 0.001) -> PrimitiveBoxState {
        lock.lock()
        defer { lock.unlock() }
        return Self.convertSnapshot(facade.applyManualDimension(Int32(axis), measuredMeters, instrumentStdMeters))
    }

    @discardableResult
    public func setFaceHypothesis(face: PrimitiveFace, hypothesis: FaceHypothesisKind, offsetMeters: Double = 0.0) -> PrimitiveBoxState {
        lock.lock()
        defer { lock.unlock() }
        let cxxFace = roomtwin.geometry.FaceIndex(rawValue: Int32(face.rawValue)) ?? .BackNegZ
        let cxxHyp: roomtwin.geometry.FaceHypothesisCode
        switch hypothesis {
        case .flatDefault: cxxHyp = .FlatDefault
        case .recessed: cxxHyp = .Recessed
        case .protruding: cxxHyp = .Protruding
        case .unboundedUnknown: cxxHyp = .UnboundedUnknown
        }
        return Self.convertSnapshot(facade.setFaceHypothesis(cxxFace, cxxHyp, offsetMeters))
    }

    @discardableResult
    public func trimFace(_ face: PrimitiveFace, deltaMeters: Double) -> PrimitiveBoxState {
        lock.lock()
        defer { lock.unlock() }
        let cxxFace = roomtwin.geometry.FaceIndex(rawValue: Int32(face.rawValue)) ?? .FrontPosZ
        return Self.convertSnapshot(facade.trimFace(cxxFace, deltaMeters))
    }

    @discardableResult
    public func applyScaleCalibration(
        scaleFactor: Double,
        relativeScaleStd: Double,
        provenanceRootHash: Int32
    ) -> PrimitiveBoxState {
        lock.lock()
        defer { lock.unlock() }
        return Self.convertSnapshot(
            facade.applyScaleCalibration(scaleFactor, relativeScaleStd, provenanceRootHash)
        )
    }

    @discardableResult
    public func shiftPrimitive4DoF(
        deltaWorld: SIMD3<Double>,
        deltaYawRadians: Double
    ) -> PrimitiveBoxState {
        lock.lock()
        defer { lock.unlock() }
        return Self.convertSnapshot(
            facade.shiftPrimitive4DoF(deltaWorld.x, deltaWorld.y, deltaWorld.z, deltaYawRadians)
        )
    }

    public func evaluateFaceFlatness(
        face: PrimitiveFace,
        worldPoints: [SIMD3<Double>]
    ) -> FlatnessAssessmentResult {
        lock.lock()
        defer { lock.unlock() }
        let cxxFace = roomtwin.geometry.FaceIndex(rawValue: Int32(face.rawValue)) ?? .FrontPosZ
        let cxxPts = worldPoints.map { roomtwin.geometry.Vec3d(x: $0.x, y: $0.y, z: $0.z) }
        let res = cxxPts.withUnsafeBufferPointer { buf in
            facade.evaluateFaceFlatness(cxxFace, buf.baseAddress, Int32(buf.count))
        }
        return FlatnessAssessmentResult(
            sampleCount: Int(res.sampleCount),
            maxProtrusionMeters: res.maxProtrusionMeters,
            maxRecessMeters: res.maxRecessMeters,
            rmsMeters: res.rmsMeters,
            hasSignificantBump: res.hasSignificantBump
        )
    }

    @discardableResult
    public func fitMultiShape(
        worldPoints: [SIMD3<Double>],
        seedWorldPos: SIMD3<Double>,
        seedNormalWorld: SIMD3<Double>,
        requestedKind: FittedShapeKind = .auto,
        cameraWorldPos: SIMD3<Double>,
        depthNoiseMeters: Double = 0.015
    ) -> FittedShapeState {
        lock.lock()
        defer { lock.unlock() }
        let cxxPts = worldPoints.map { roomtwin.geometry.Vec3d(x: $0.x, y: $0.y, z: $0.z) }
        let seedP = roomtwin.geometry.Vec3d(x: seedWorldPos.x, y: seedWorldPos.y, z: seedWorldPos.z)
        let seedN = roomtwin.geometry.Vec3d(x: seedNormalWorld.x, y: seedNormalWorld.y, z: seedNormalWorld.z)
        let camP = roomtwin.geometry.Vec3d(x: cameraWorldPos.x, y: cameraWorldPos.y, z: cameraWorldPos.z)
        let cxxKind = Self.toCxxShapeKind(requestedKind)
        let snap = cxxPts.withUnsafeBufferPointer { buf in
            facade.fitMultiShape(buf.baseAddress, Int32(buf.count), seedP, seedN, cxxKind, camP, depthNoiseMeters)
        }
        return Self.convertShapeSnapshot(snap)
    }

    public func activeShapeState() -> FittedShapeState {
        lock.lock()
        defer { lock.unlock() }
        return Self.convertShapeSnapshot(facade.activeShapeSnapshot())
    }

    @discardableResult
    public func refineFactorGraphFP64(
        faceObservations: [FactorGraphFaceInput] = [],
        lengthObservations: [FactorGraphLengthInput] = [],
        scaleObservations: [FactorGraphScaleInput] = []
    ) -> FactorGraphSolveReportResult {
        lock.lock()
        defer { lock.unlock() }
        let cxxFaces = faceObservations.map {
            roomtwin.geometry.FactorGraphFaceObs(
                faceIndex: Int32($0.face.rawValue),
                measuredCoordMeters: $0.measuredCoordMeters,
                stdDevMeters: $0.stdDevMeters,
                huberDeltaMeters: $0.huberDeltaMeters
            )
        }
        let cxxLengths = lengthObservations.map {
            roomtwin.geometry.FactorGraphLengthObs(
                axis: Int32($0.axis),
                measuredLengthMeters: $0.measuredLengthMeters,
                stdDevMeters: $0.stdDevMeters
            )
        }
        let cxxScales = scaleObservations.map {
            roomtwin.geometry.FactorGraphScaleObs(
                measuredScale: $0.measuredScale,
                relativeStdDev: $0.relativeStdDev,
                provenanceRootHash: $0.provenanceRootHash
            )
        }
        let out = cxxFaces.withUnsafeBufferPointer { fBuf in
            cxxLengths.withUnsafeBufferPointer { lBuf in
                cxxScales.withUnsafeBufferPointer { sBuf in
                    facade.refineFactorGraphFP64(
                        fBuf.baseAddress, Int32(fBuf.count),
                        lBuf.baseAddress, Int32(lBuf.count),
                        sBuf.baseAddress, Int32(sBuf.count)
                    )
                }
            }
        }
        return FactorGraphSolveReportResult(
            converged: out.converged,
            iterations: Int(out.iterations),
            initialCost: out.initialCost,
            finalCost: out.finalCost,
            estimatedScale: out.estimatedScale,
            scaleStdDev: out.scaleStdDev,
            widthMeters: out.widthMeters,
            heightMeters: out.heightMeters,
            depthMeters: out.depthMeters,
            widthStdMeters: out.widthStdMeters,
            heightStdMeters: out.heightStdMeters,
            depthStdMeters: out.depthStdMeters,
            covWidthHeightMetersSq: out.covWidthHeightMetersSq,
            covWidthDepthMetersSq: out.covWidthDepthMetersSq,
            outlierCount: Int(out.outlierCount)
        )
    }

    public func activePrimitiveState() -> PrimitiveBoxState {
        lock.lock()
        defer { lock.unlock() }
        return Self.convertSnapshot(facade.activePrimitiveSnapshot())
    }

    private static func convertFace(_ f: roomtwin.geometry.FaceStateSnapshot) -> PrimitiveFaceState {
        let face = PrimitiveFace(rawValue: Int(f.face.rawValue)) ?? .frontPosZ
        let obs: ObservabilitySource
        switch f.observability {
        case .Observed: obs = .observed
        case .Inferred: obs = .inferred
        case .UserMeasured: obs = .userMeasured
        case .UserAssumed: obs = .userAssumed
        case .Unknown: obs = .unknown
        @unknown default: obs = .unknown
        }
        let hyp: FaceHypothesisKind
        switch f.hypothesis {
        case .FlatDefault: hyp = .flatDefault
        case .Recessed: hyp = .recessed
        case .Protruding: hyp = .protruding
        case .UnboundedUnknown: hyp = .unboundedUnknown
        @unknown default: hyp = .flatDefault
        }
        return PrimitiveFaceState(
            face: face,
            observability: obs,
            hypothesis: hyp,
            coordinateMeters: f.coordinateMeters,
            stdDevMeters: f.stdDevMeters,
            hypothesisOffsetMeters: f.hypothesisOffsetMeters,
            observationCount: Int(f.observationCount)
        )
    }

    private static func convertSnapshot(_ s: roomtwin.geometry.PrimitiveBoxSnapshot) -> PrimitiveBoxState {
        PrimitiveBoxState(
            initialized: s.initialized,
            centerX: s.centerWorld.x,
            centerY: s.centerWorld.y,
            centerZ: s.centerWorld.z,
            yawRadians: s.yawRadians,
            widthMeters: s.widthMeters,
            heightMeters: s.heightMeters,
            depthMeters: s.depthMeters,
            widthStdMeters: s.widthStdMeters,
            heightStdMeters: s.heightStdMeters,
            depthStdMeters: s.depthStdMeters,
            fusedFrameCount: Int(s.fusedFrameCount),
            distinctViewBins: Int(s.distinctViewBins),
            hasUnboundedUnknownFace: s.hasUnboundedUnknownFace,
            appliedScaleFactor: s.appliedScaleFactor,
            scaleProvenanceHash: s.scaleProvenanceHash,
            faces: [
                convertFace(s.faceRight),
                convertFace(s.faceLeft),
                convertFace(s.faceTop),
                convertFace(s.faceBottom),
                convertFace(s.faceFront),
                convertFace(s.faceBack),
            ]
        )
    }

    private static func toCxxShapeKind(_ kind: FittedShapeKind) -> roomtwin.geometry.ShapeKind {
        switch kind {
        case .auto: return .Auto
        case .planar: return .Planar
        case .box: return .Box
        case .cylinder: return .Cylinder
        case .freeform: return .Freeform
        }
    }

    private static func fromCxxShapeKind(_ kind: roomtwin.geometry.ShapeKind) -> FittedShapeKind {
        switch kind {
        case .Auto: return .auto
        case .Planar: return .planar
        case .Box: return .box
        case .Cylinder: return .cylinder
        case .Freeform: return .freeform
        @unknown default: return .box
        }
    }

    private static func convertShapeSnapshot(_ s: roomtwin.geometry.FittedShapeSnapshot) -> FittedShapeState {
        FittedShapeState(
            initialized: s.initialized,
            requestedKind: fromCxxShapeKind(s.requestedKind),
            detectedKind: fromCxxShapeKind(s.detectedKind),
            centerX: s.centerWorld.x,
            centerY: s.centerWorld.y,
            centerZ: s.centerWorld.z,
            yawRadians: s.yawRadians,
            planeNormalX: s.planeNormalWorld.x,
            planeNormalY: s.planeNormalWorld.y,
            planeNormalZ: s.planeNormalWorld.z,
            planeAxisUX: s.planeAxisUWorld.x,
            planeAxisUY: s.planeAxisUWorld.y,
            planeAxisUZ: s.planeAxisUWorld.z,
            planeAxisVX: s.planeAxisVWorld.x,
            planeAxisVY: s.planeAxisVWorld.y,
            planeAxisVZ: s.planeAxisVWorld.z,
            planeWidthMeters: s.planeWidthMeters,
            planeHeightMeters: s.planeHeightMeters,
            planeWidthStdMeters: s.planeWidthStdMeters,
            planeHeightStdMeters: s.planeHeightStdMeters,
            planeThicknessMeters: s.planeThicknessMeters,
            planeRmsMeters: s.planeRmsMeters,
            cylinderRadiusMeters: s.cylinderRadiusMeters,
            cylinderRadiusStdMeters: s.cylinderRadiusStdMeters,
            cylinderHeightMeters: s.cylinderHeightMeters,
            cylinderHeightStdMeters: s.cylinderHeightStdMeters,
            cylinderCircularityRmsMeters: s.cylinderCircularityRmsMeters,
            widthMeters: s.widthMeters,
            heightMeters: s.heightMeters,
            depthMeters: s.depthMeters,
            widthStdMeters: s.widthStdMeters,
            heightStdMeters: s.heightStdMeters,
            depthStdMeters: s.depthStdMeters,
            depthObserved: s.depthObserved,
            samplePointCount: Int(s.samplePointCount),
            boxPerimeterRmsMeters: s.boxPerimeterRmsMeters,
            hasUnboundedUnknownFace: s.hasUnboundedUnknownFace,
            boxState: convertSnapshot(s.boxSnapshot)
        )
    }
}
