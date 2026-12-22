import Foundation
import simd

public struct RigidAnchorObservation: Sendable, Equatable {
    public var anchorId: String
    public var position: SIMD3<Double>
    public var rigidity: ObjectRigidity
    public var epochStatus: AnchorEpochStatus

    public init(
        anchorId: String,
        position: SIMD3<Double>,
        rigidity: ObjectRigidity = .static,
        epochStatus: AnchorEpochStatus = .stationary
    ) {
        self.anchorId = anchorId
        self.position = position
        self.rigidity = rigidity
        self.epochStatus = epochStatus
    }
}

public enum RegistrationTierOutcome: String, Codable, Sendable {
    case tier1AutoStaticAligned
    case tier2HumanAssistedAligned
    case tier3IndependentSubmap
}

public struct Transform4DoF: Codable, Sendable, Equatable {
    public var tx: Double
    public var ty: Double
    public var tz: Double
    public var yawRadians: Double

    public init(tx: Double = 0, ty: Double = 0, tz: Double = 0, yawRadians: Double = 0) {
        self.tx = tx
        self.ty = ty
        self.tz = tz
        self.yawRadians = yawRadians
    }

    public func apply(to point: SIMD3<Double>) -> SIMD3<Double> {
        let c = cos(yawRadians)
        let s = sin(yawRadians)
        return SIMD3<Double>(
            c * point.x + s * point.z + tx,
            point.y + ty,
            -s * point.x + c * point.z + tz
        )
    }

    public func inverted() -> Transform4DoF {
        let invYaw = -yawRadians
        let c = cos(invYaw)
        let s = sin(invYaw)
        let invTx = -(c * tx + s * tz)
        let invTy = -ty
        let invTz = -(-s * tx + c * tz)
        return Transform4DoF(tx: invTx, ty: invTy, tz: invTz, yawRadians: invYaw)
    }
}

public struct SubmapRegistrationResult: Sendable, Equatable {
    public var outcome: RegistrationTierOutcome
    public var transformWorldFromSubmap: Transform4DoF
    public var inlierCount: Int
    public var inlierRMSE: Double
    public var submapId: String
    public var reason: String
}

/// Implements SPEC §3.3 3-Tier Cross-Session Registration Fallback Ladder:
/// - Tier 1: Auto RANSAC 4-DoF alignment using ONLY stationary rigid anchors (moved tags & articulated/soft items excluded!).
/// - Tier 2: Human-assisted 2–3 point or translucent 4-DoF overlay alignment.
/// - Tier 3: Independent Submap creation when automatic/manual alignment fails (never silently corrupts global room map!).
public enum SubmapRegistrationEngine {
    /// Solves exact closed-form 4-DoF (X, Y, Z, Yaw) transform mapping `sourcePoints` -> `targetPoints`.
    public static func solve4DoFProcrustes(source: [SIMD3<Double>], target: [SIMD3<Double>]) -> Transform4DoF? {
        guard source.count >= 2, source.count == target.count else { return nil }
        let n = Double(source.count)
        let srcMean = source.reduce(SIMD3<Double>.zero, +) / n
        let dstMean = target.reduce(SIMD3<Double>.zero, +) / n

        // Maximize sum of dot(R_y(yaw) * p_i, q_i) in XZ plane:
        // R_y(yaw) * (x, z) = (c*x + s*z, -s*x + c*z)
        var sumCos = 0.0
        var sumSin = 0.0
        for i in 0..<source.count {
            let p = source[i] - srcMean
            let q = target[i] - dstMean
            sumCos += p.x * q.x + p.z * q.z
            sumSin += p.z * q.x - p.x * q.z
        }
        guard hypot(sumCos, sumSin) > 1e-9 else { return nil }
        let yaw = atan2(sumSin, sumCos)

        let c = cos(yaw)
        let s = sin(yaw)
        let rotSrcMean = SIMD3<Double>(
            c * srcMean.x + s * srcMean.z,
            srcMean.y,
            -s * srcMean.x + c * srcMean.z
        )
        let t = dstMean - rotSrcMean
        return Transform4DoF(tx: t.x, ty: t.y, tz: t.z, yawRadians: yaw)
    }

    /// Runs Tier 1 Automatic Static RANSAC 4-DoF Alignment, falling back cleanly to Tier 3 Independent Submap
    /// if anchors were moved, non-rigid, insufficient, or residual exceeds `maxInlierRMSE`.
    public static func attemptTier1AutoAlignment(
        submapId: String,
        submapAnchors: [RigidAnchorObservation],
        worldAnchors: [RigidAnchorObservation],
        inlierThresholdMeters: Double = 0.04,
        maxInlierRMSE: Double = 0.035
    ) -> SubmapRegistrationResult {
        // Strictly filter to static + stationary anchors (reject moved Placement Epochs & doors/curtains!).
        let validWorld = Dictionary(
            uniqueKeysWithValues:
                worldAnchors
                .filter { $0.rigidity == .static && $0.epochStatus == .stationary }
                .map { ($0.anchorId, $0.position) }
        )
        var pairs: [(src: SIMD3<Double>, dst: SIMD3<Double>)] = []
        for a in submapAnchors where a.rigidity == .static && a.epochStatus == .stationary {
            if let wPos = validWorld[a.anchorId] {
                pairs.append((a.position, wPos))
            }
        }

        guard pairs.count >= 2 else {
            return SubmapRegistrationResult(
                outcome: .tier3IndependentSubmap,
                transformWorldFromSubmap: Transform4DoF(),
                inlierCount: pairs.count,
                inlierRMSE: .infinity,
                submapId: submapId,
                reason: "静态刚性锚点不足（标记已移动或含可变物体），已安全降级为独立子图"
            )
        }

        // Exhaustive 2-point RANSAC over matched static anchors to reject any unflagged moved tag,
        // breaking consensus-size ties strictly by lowest inlier RMSE!
        var bestInliers: [Int] = []
        var bestRMSE = Double.infinity
        var bestTransform = Transform4DoF()

        for i in 0..<pairs.count {
            for j in (i + 1)..<pairs.count {
                guard let cand = solve4DoFProcrustes(source: [pairs[i].src, pairs[j].src], target: [pairs[i].dst, pairs[j].dst]) else {
                    continue
                }
                var inliers: [Int] = []
                var sumSq = 0.0
                for k in 0..<pairs.count {
                    let err = simd_distance(cand.apply(to: pairs[k].src), pairs[k].dst)
                    if err <= inlierThresholdMeters {
                        inliers.append(k)
                        sumSq += err * err
                    }
                }
                guard inliers.count >= 2 else { continue }
                let candRMSE = sqrt(sumSq / Double(inliers.count))
                if inliers.count > bestInliers.count
                    || (inliers.count == bestInliers.count && candRMSE < bestRMSE - 1e-6)
                {
                    bestInliers = inliers
                    bestRMSE = candRMSE
                    bestTransform = cand
                }
            }
        }

        guard bestInliers.count >= 2 else {
            return SubmapRegistrationResult(
                outcome: .tier3IndependentSubmap,
                transformWorldFromSubmap: Transform4DoF(),
                inlierCount: bestInliers.count,
                inlierRMSE: .infinity,
                submapId: submapId,
                reason: "RANSAC 校验未通过（锚点几何不一致），拒绝硬拼并转为独立子图"
            )
        }

        // Refit on all consensus inliers
        let inlierSrc = bestInliers.map { pairs[$0].src }
        let inlierDst = bestInliers.map { pairs[$0].dst }
        let refined = solve4DoFProcrustes(source: inlierSrc, target: inlierDst) ?? bestTransform

        var sumSq = 0.0
        for idx in 0..<inlierSrc.count {
            let e = simd_distance(refined.apply(to: inlierSrc[idx]), inlierDst[idx])
            sumSq += e * e
        }
        let rmse = sqrt(sumSq / Double(inlierSrc.count))

        if rmse <= maxInlierRMSE {
            return SubmapRegistrationResult(
                outcome: .tier1AutoStaticAligned,
                transformWorldFromSubmap: refined,
                inlierCount: bestInliers.count,
                inlierRMSE: rmse,
                submapId: submapId,
                reason: String(format: "Tier 1 自动静态重定位成功（%d 内点，RMSE %.1fmm）", bestInliers.count, rmse * 1000.0)
            )
        }

        return SubmapRegistrationResult(
            outcome: .tier3IndependentSubmap,
            transformWorldFromSubmap: Transform4DoF(),
            inlierCount: bestInliers.count,
            inlierRMSE: rmse,
            submapId: submapId,
            reason: String(format: "残差过高 (RMSE %.1fmm > %.0fmm)，建议改用 Tier 2 手动叠图或独立子图", rmse * 1000.0, maxInlierRMSE * 1000.0)
        )
    }

    /// Tier 2 Human-in-the-loop alignment from 2–3 user-picked rigid corners/features.
    /// Rejects incompatible correspondences whose rigid 4-DoF residual exceeds `maxResidualMeters`.
    public static func applyTier2ManualPointAlignment(
        submapId: String,
        pickedSubmapPoints: [SIMD3<Double>],
        pickedWorldPoints: [SIMD3<Double>],
        maxResidualMeters: Double = 0.08
    ) -> SubmapRegistrationResult {
        guard pickedSubmapPoints.count >= 2,
            pickedSubmapPoints.count == pickedWorldPoints.count,
            let tf = solve4DoFProcrustes(source: pickedSubmapPoints, target: pickedWorldPoints)
        else {
            return SubmapRegistrationResult(
                outcome: .tier3IndependentSubmap,
                transformWorldFromSubmap: Transform4DoF(),
                inlierCount: 0,
                inlierRMSE: .infinity,
                submapId: submapId,
                reason: "需要至少 2 对非重合特征点"
            )
        }
        var sumSq = 0.0
        for i in 0..<pickedSubmapPoints.count {
            let e = simd_distance(tf.apply(to: pickedSubmapPoints[i]), pickedWorldPoints[i])
            sumSq += e * e
        }
        let rmse = sqrt(sumSq / Double(pickedSubmapPoints.count))
        guard rmse <= maxResidualMeters else {
            return SubmapRegistrationResult(
                outcome: .tier3IndependentSubmap,
                transformWorldFromSubmap: Transform4DoF(),
                inlierCount: 0,
                inlierRMSE: rmse,
                submapId: submapId,
                reason: String(
                    format: "Tier 2 对应点几何间距不匹配（RMSE %.0fmm > %.0fmm），已拒绝错误对齐，请核对特征点顺序后重试",
                    rmse * 1000.0, maxResidualMeters * 1000.0)
            )
        }
        return SubmapRegistrationResult(
            outcome: .tier2HumanAssistedAligned,
            transformWorldFromSubmap: tf,
            inlierCount: pickedSubmapPoints.count,
            inlierRMSE: rmse,
            submapId: submapId,
            reason: String(format: "Tier 2 人机辅助对齐完成（RMSE %.1fmm）", rmse * 1000.0)
        )
    }
}
