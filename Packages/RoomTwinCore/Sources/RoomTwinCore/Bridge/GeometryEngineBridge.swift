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
}
