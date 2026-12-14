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
}
