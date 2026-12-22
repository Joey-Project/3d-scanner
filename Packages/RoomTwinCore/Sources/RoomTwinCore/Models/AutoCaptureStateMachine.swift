import Foundation
import simd

public enum AutoCapturePhase: String, Codable, Sendable, Equatable {
    case off
    case searching
    case aligning
    case stabilising
    case capturing
    case cooldown
}

public struct AutoCaptureEvaluation: Sendable, Equatable {
    public var phase: AutoCapturePhase
    public var stabilityProgress: Double  // 0..1
    public var shouldTriggerCapture: Bool
    public var guidanceText: String
    public var nearestBaselineMeters: Double
    public var nearestAngleDegrees: Double
}

/// Handheld-friendly tolerance-zone auto-capture state machine:
/// searching -> aligning -> stabilising (~0.35s) -> capturing -> cooldown.
public final class AutoCaptureStateMachine: @unchecked Sendable {
    public var minSharpnessScore: Double = 14.0
    public var maxAngularRateRadPerSec: Double = 0.55
    public var minBaselineMeters: Double = 0.14
    public var minViewAngleDegrees: Double = 12.0
    public var requiredHoldSeconds: Double = 0.35
    public var cooldownSeconds: Double = 1.1

    private var capturedViewPositions: [SIMD3<Double>] = []
    private var capturedViewDirections: [SIMD3<Double>] = []
    private var stableSinceTimestamp: Double?
    private var lastCaptureTimestamp: Double = -100.0
    private var isCapturingInFlight: Bool = false

    public init() {}

    public func reset() {
        capturedViewPositions.removeAll()
        capturedViewDirections.removeAll()
        stableSinceTimestamp = nil
        lastCaptureTimestamp = -100.0
        isCapturingInFlight = false
    }

    public func markCaptureFinished(accepted: Bool, cameraPos: SIMD3<Double>, viewDir: SIMD3<Double>, timestamp: Double) {
        isCapturingInFlight = false
        stableSinceTimestamp = nil
        lastCaptureTimestamp = timestamp
        if accepted {
            capturedViewPositions.append(cameraPos)
            let len = simd_length(viewDir)
            capturedViewDirections.append(len > 1e-6 ? viewDir / len : SIMD3<Double>(0, 0, 1))
        }
    }

    public func evaluate(
        enabled: Bool,
        timestamp: Double,
        sharpnessScore: Double,
        gyroMagnitudeRadPerSec: Double,
        cameraPos: SIMD3<Double>,
        targetCenter: SIMD3<Double>,
        hasValidDepthInROI: Bool
    ) -> AutoCaptureEvaluation {
        guard enabled else {
            stableSinceTimestamp = nil
            return AutoCaptureEvaluation(
                phase: .off,
                stabilityProgress: 0,
                shouldTriggerCapture: false,
                guidanceText: "Auto-capture off",
                nearestBaselineMeters: 0,
                nearestAngleDegrees: 0
            )
        }

        if isCapturingInFlight {
            return AutoCaptureEvaluation(
                phase: .capturing,
                stabilityProgress: 1.0,
                shouldTriggerCapture: false,
                guidanceText: "Capturing & fusing...",
                nearestBaselineMeters: 0,
                nearestAngleDegrees: 0
            )
        }

        if timestamp - lastCaptureTimestamp < cooldownSeconds {
            return AutoCaptureEvaluation(
                phase: .cooldown,
                stabilityProgress: 0,
                shouldTriggerCapture: false,
                guidanceText: "Move to a new angle",
                nearestBaselineMeters: 0,
                nearestAngleDegrees: 0
            )
        }

        guard hasValidDepthInROI else {
            stableSinceTimestamp = nil
            return AutoCaptureEvaluation(
                phase: .searching,
                stabilityProgress: 0,
                shouldTriggerCapture: false,
                guidanceText: "Aim ROI box at target object",
                nearestBaselineMeters: 0,
                nearestAngleDegrees: 0
            )
        }

        // Compute novelty against all previously accepted viewpoints.
        let rawDir = cameraPos - targetCenter
        let dirLen = simd_length(rawDir)
        let viewDir = dirLen > 1e-6 ? rawDir / dirLen : SIMD3<Double>(0, 0, 1)

        var minDist = Double.greatestFiniteMagnitude
        var minAngleDeg = 180.0
        if capturedViewPositions.isEmpty {
            minDist = 1.0
            minAngleDeg = 90.0
        } else {
            for i in 0..<capturedViewPositions.count {
                let d = simd_distance(cameraPos, capturedViewPositions[i])
                if d < minDist { minDist = d }
                let dotVal = max(-1.0, min(1.0, simd_dot(viewDir, capturedViewDirections[i])))
                let ang = acos(dotVal) * 180.0 / .pi
                if ang < minAngleDeg { minAngleDeg = ang }
            }
        }

        let novelEnough = capturedViewPositions.isEmpty || (minDist >= minBaselineMeters) || (minAngleDeg >= minViewAngleDegrees)
        guard novelEnough else {
            stableSinceTimestamp = nil
            return AutoCaptureEvaluation(
                phase: .aligning,
                stabilityProgress: 0,
                shouldTriggerCapture: false,
                guidanceText: "Shift ~15cm or rotate to new side",
                nearestBaselineMeters: minDist,
                nearestAngleDegrees: minAngleDeg
            )
        }

        guard sharpnessScore >= minSharpnessScore else {
            stableSinceTimestamp = nil
            return AutoCaptureEvaluation(
                phase: .aligning,
                stabilityProgress: 0,
                shouldTriggerCapture: false,
                guidanceText: "Low edge contrast — frame object edge",
                nearestBaselineMeters: minDist,
                nearestAngleDegrees: minAngleDeg
            )
        }

        guard gyroMagnitudeRadPerSec <= maxAngularRateRadPerSec else {
            stableSinceTimestamp = nil
            return AutoCaptureEvaluation(
                phase: .aligning,
                stabilityProgress: 0,
                shouldTriggerCapture: false,
                guidanceText: "Hold phone steady...",
                nearestBaselineMeters: minDist,
                nearestAngleDegrees: minAngleDeg
            )
        }

        if let start = stableSinceTimestamp {
            let held = max(0.0, timestamp - start)
            let progress = min(1.0, held / requiredHoldSeconds)
            if held >= requiredHoldSeconds {
                isCapturingInFlight = true
                return AutoCaptureEvaluation(
                    phase: .capturing,
                    stabilityProgress: 1.0,
                    shouldTriggerCapture: true,
                    guidanceText: "Auto-capturing...",
                    nearestBaselineMeters: minDist,
                    nearestAngleDegrees: minAngleDeg
                )
            }
            return AutoCaptureEvaluation(
                phase: .stabilising,
                stabilityProgress: progress,
                shouldTriggerCapture: false,
                guidanceText: "Steady... locking frame",
                nearestBaselineMeters: minDist,
                nearestAngleDegrees: minAngleDeg
            )
        } else {
            stableSinceTimestamp = timestamp
            return AutoCaptureEvaluation(
                phase: .stabilising,
                stabilityProgress: 0.05,
                shouldTriggerCapture: false,
                guidanceText: "Steady... locking frame",
                nearestBaselineMeters: minDist,
                nearestAngleDegrees: minAngleDeg
            )
        }
    }
}
