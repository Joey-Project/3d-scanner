import Foundation
import simd

public struct InstanceCollisionReport: Sendable, Equatable {
    public var instanceId: String
    public var status: FitDecisionStatus
    public var collidingWithNames: [String]
    public var wallViolation: Bool
    public var notes: String
}

public struct CorridorTurnAssessment: Sendable, Equatable {
    public var status: FitDecisionStatus
    public var minClearanceMeters: Double
    public var clearanceStdMeters: Double
    public var passProbability: Double
    public var summaryText: String
}

/// Probabilistic 2D/3D layout collision & moving-path checker:
/// - Evaluates Inner Bound (guaranteed solid core) vs Outer Bound (+2*sigma uncertainty shell + door/drawer swing sweep).
/// - Outputs 4-state decisions (`pass`, `fail`, `marginalNeedsRemeasure`, `blockedByUnknown`).
/// - Evaluates L-shaped hallway/doorway turn clearance for moving large cabinets/sofas.
public enum LayoutCollisionEngine {
    private struct OBB2D {
        var center: SIMD2<Double>
        var axisX: SIMD2<Double>
        var axisZ: SIMD2<Double>
        var halfW: Double
        var halfD: Double
    }

    public static func evaluateRoomLayout(
        room: RoomShellRecord,
        instances: [RoomObjectInstance]
    ) -> [String: InstanceCollisionReport] {
        var reports: [String: InstanceCollisionReport] = [:]
        let roomPoly = room.effectivePolygonXZ()
        let wallMargin = max(0.004, 2.0 * room.wallStdMeters)

        for item in instances {
            // Guaranteed-solid inner core contracted by -2*sigma (certain occupancy) vs +2*sigma outer envelope!
            let innerA = makeOBB(for: item, outerMultiplier: -2.0, includeSwing: false)
            let outerA = makeOBB(for: item, outerMultiplier: 2.0, includeSwing: item.swingOpenEnabled)

            var definiteHits: [String] = []
            var marginalHits: [String] = []
            var blockedByUnknown = item.hasUnboundedUnknownFace
            var wallDefinite = false
            var wallMarginal = false

            // 1. Room wall bounds against ACTUAL concave/orthogonal polygon (handles L-shaped & 凹字形 corridors!):
            // Definite wall collision requires the -2σ contracted solid core to penetrate OUTSIDE the nominal
            // wall polygon beyond the wall's own 2σ uncertainty band (`wallMargin`); smaller overlaps are marginal!
            if obbExceedsPolygonOutset(innerA, polygon: roomPoly, outsetMargin: wallMargin) {
                wallDefinite = true
            } else if obbViolatesPolygon(outerA, polygon: roomPoly, insetMargin: wallMargin) {
                wallMarginal = true
            }

            // 1b. Vertical floor & ceiling clearance bounds (floor contact yMeters == 0 is normal support;
            // definite ceiling violation requires even the -2σ contracted solid top to exceed room ceiling!)
            let verticalSigma = max(0.0, item.heightStdMeters)
            let topInnerSolid = item.yMeters + max(0.005, item.heightMeters - 2.0 * verticalSigma)
            let topOuter = item.yMeters + item.heightMeters + 2.0 * verticalSigma
            if item.yMeters < -1e-4 || topInnerSolid > room.heightMeters + wallMargin {
                wallDefinite = true
            } else if topOuter > room.heightMeters - wallMargin {
                wallMarginal = true
            }

            // 2. Pairwise furniture OBB checks (contracted -2σ inner solid vs expanded +2σ outer shell in BOTH XZ and Y!)
            for other in instances where other.id != item.id {
                let itemInnerBot = item.yMeters + (item.yMeters > 1e-4 ? 2.0 * item.heightStdMeters : 0.0)
                let itemInnerTop = item.yMeters + max(0.005, item.heightMeters - 2.0 * item.heightStdMeters)
                let otherInnerBot = other.yMeters + (other.yMeters > 1e-4 ? 2.0 * other.heightStdMeters : 0.0)
                let otherInnerTop = other.yMeters + max(0.005, other.heightMeters - 2.0 * other.heightStdMeters)
                let yInnerOverlap = (itemInnerBot < otherInnerTop) && (otherInnerBot < itemInnerTop)

                let yOuterOverlap =
                    (item.yMeters - 2.0 * item.heightStdMeters
                        < other.yMeters + other.heightMeters + 2.0 * other.heightStdMeters)
                    && (other.yMeters - 2.0 * other.heightStdMeters
                        < item.yMeters + item.heightMeters + 2.0 * item.heightStdMeters)
                guard yOuterOverlap else { continue }

                let innerB = makeOBB(for: other, outerMultiplier: -2.0, includeSwing: false)
                let outerB = makeOBB(for: other, outerMultiplier: 2.0, includeSwing: other.swingOpenEnabled)

                if yInnerOverlap && obbIntersects(innerA, innerB) {
                    definiteHits.append(other.name)
                } else if obbIntersects(outerA, outerB) {
                    marginalHits.append(other.name)
                    if other.hasUnboundedUnknownFace {
                        blockedByUnknown = true
                    }
                }
            }

            let status: FitDecisionStatus
            let note: String
            if wallDefinite || !definiteHits.isEmpty {
                status = .fail
                let targets = (wallDefinite ? ["墙体"] : []) + definiteHits
                note = "确定冲突：与 \(targets.joined(separator: "、")) 重叠"
            } else if item.hasUnboundedUnknownFace || (blockedByUnknown && (wallMarginal || !marginalHits.isEmpty)) {
                status = .blockedByUnknown
                note = "未知面阻断：物体含未观测面，无法给出确定可行结论，需先补拍或确认假设"
            } else if wallMarginal || !marginalHits.isEmpty {
                status = .marginalNeedsRemeasure
                let targets = (wallMarginal ? ["墙体误差壳"] : []) + marginalHits
                note = "临界不确定：±2σ 误差壳或开门扫掠区接近 \(targets.joined(separator: "、"))"
            } else {
                status = .pass
                note = "确定可行（含 ±2σ 误差壳与开启空间）"
            }

            reports[item.id] = InstanceCollisionReport(
                instanceId: item.id,
                status: status,
                collidingWithNames: definiteHits.isEmpty ? marginalHits : definiteHits,
                wallViolation: wallDefinite || wallMarginal,
                notes: note
            )
        }
        return reports
    }

    /// Evaluates whether a rectangular furniture piece (`length x width`) can turn around an L-shaped corridor
    /// of hallway widths `corridor1Meters` and `corridor2Meters` with uncertainty propagation.
    /// Necessary & sufficient rigid-body turning condition for an L-corner:
    ///   max_theta in (0, pi/2): L * sin(theta) * cos(theta) / ... -> exact swept inner-corner diagonal check:
    ///   For every angle theta in (0, pi/2), the corridor supports length <= C1 / sin(theta) + C2 / cos(theta) - W * (cot(theta) + tan(theta))?
    ///   Exact classical sofa/ladder L-turn formula:
    ///   `L_max(C1, C2, W) = min_{theta in (0, pi/2)} [ (C1 - W*cos(theta)) / sin(theta) + (C2 - W*sin(theta)) / cos(theta) ]`
    public static func evaluateCorridorLTurn(
        objectLengthMeters: Double,
        objectLengthStdMeters: Double,
        objectWidthMeters: Double,
        objectWidthStdMeters: Double,
        corridor1Meters: Double,
        corridor2Meters: Double,
        corridorStdMeters: Double = 0.01,
        hasUnboundedUnknownFace: Bool = false
    ) -> CorridorTurnAssessment {
        let objLength = max(objectLengthMeters, objectWidthMeters)
        let objWidth = min(objectLengthMeters, objectWidthMeters)
        let sL = max(0.0005, objectLengthStdMeters)
        let sW = max(0.0005, objectWidthStdMeters)
        let sC = max(0.0005, corridorStdMeters)

        if hasUnboundedUnknownFace {
            return CorridorTurnAssessment(
                status: .blockedByUnknown,
                minClearanceMeters: 0,
                clearanceStdMeters: 0,
                passProbability: 0,
                summaryText: "搬运判定阻断：物体含未知凸起/未观测背面，无法保证过转角"
            )
        }

        // 0. Check translation-only route (sliding through the L-intersection without rotating!)
        // Valid whenever both dimensions fit inside the two corridors in either orientation.
        func evalSlide(alongC1 d1: Double, std1: Double, alongC2 d2: Double, std2: Double) -> (gap: Double, std: Double, prob: Double) {
            let g1 = corridor1Meters - d1
            let sd1 = max(1e-4, hypot(std1, sC))
            let p1 = 0.5 * erfc(-(g1 / sd1) / sqrt(2.0))
            let g2 = corridor2Meters - d2
            let sd2 = max(1e-4, hypot(std2, sC))
            let p2 = 0.5 * erfc(-(g2 / sd2) / sqrt(2.0))
            // Independent clearance events across both corridor arms: joint pass probability is p1 * p2!
            let pJoint = p1 * p2
            return (p1 <= p2) ? (g1, sd1, pJoint) : (g2, sd2, pJoint)
        }
        let slideA = evalSlide(alongC1: objWidth, std1: sW, alongC2: objLength, std2: sL)
        let slideB = evalSlide(alongC1: objLength, std1: sL, alongC2: objWidth, std2: sW)
        let bestSlide = (slideA.prob >= slideB.prob) ? slideA : slideB

        // Evaluate straight-width clearance WITH uncertainty propagation before checking the L-turn!
        let minCorridor = min(corridor1Meters, corridor2Meters)
        let widthGap = minCorridor - objWidth
        let widthStd = max(1e-4, hypot(sW, sC))
        let widthProb = 0.5 * erfc(-(widthGap / widthStd) / sqrt(2.0))
        if widthProb <= 0.01 && bestSlide.prob <= 0.01 {
            return CorridorTurnAssessment(
                status: .fail,
                minClearanceMeters: widthGap,
                clearanceStdMeters: widthStd,
                passProbability: widthProb,
                summaryText: String(
                    format: "确定卡住：物体宽 %.0fmm ≥ 走廊最窄 %.0fmm（余量 %.0f±%.0fmm）",
                    objWidth * 1000, minCorridor * 1000, widthGap * 1000, widthStd * 1000)
            )
        }
        if objWidth >= minCorridor {
            let useSlide = bestSlide.prob > widthProb
            let p = useSlide ? bestSlide.prob : widthProb
            let g = useSlide ? bestSlide.gap : widthGap
            let sd = useSlide ? bestSlide.std : widthStd
            let st: FitDecisionStatus = (p >= 0.99) ? .pass : (p <= 0.01 ? .fail : .marginalNeedsRemeasure)
            return CorridorTurnAssessment(
                status: st,
                minClearanceMeters: g,
                clearanceStdMeters: sd,
                passProbability: p,
                summaryText: String(
                    format: "直行宽度临界：物体宽 %.0fmm vs 走廊 %.0fmm（余量 %+.0f±%.0fmm · P=%.1f%%）",
                    objWidth * 1000, minCorridor * 1000, g * 1000, sd * 1000, p * 100)
            )
        }

        func maxPassableLength(c1: Double, c2: Double, w: Double) -> Double {
            var bestMin = Double.greatestFiniteMagnitude
            // Sample 180 angles across (0.02 .. pi/2 - 0.02)
            for k in 1..<180 {
                let th = (Double(k) / 180.0) * (Double.pi * 0.5)
                let st = sin(th), ct = cos(th)
                let avail = (c1 - w * ct) / st + (c2 - w * st) / ct
                if avail < bestMin { bestMin = avail }
            }
            return bestMin
        }

        let maxL = maxPassableLength(c1: corridor1Meters, c2: corridor2Meters, w: objWidth)
        let clearance = maxL - objLength

        // Finite-difference uncertainty propagation for clearance = maxL(c1, c2, objWidth) - objLength
        let eps = 0.002
        let dC1 = (maxPassableLength(c1: corridor1Meters + eps, c2: corridor2Meters, w: objWidth) - maxL) / eps
        let dC2 = (maxPassableLength(c1: corridor1Meters, c2: corridor2Meters + eps, w: objWidth) - maxL) / eps
        let dW = (maxPassableLength(c1: corridor1Meters, c2: corridor2Meters, w: objWidth + eps) - maxL) / eps
        let variance = sL * sL + (dW * sW) * (dW * sW) + (dC1 * sC) * (dC1 * sC) + (dC2 * sC) * (dC2 * sC)
        let stdDev = sqrt(max(1e-9, variance))
        let turnProb = 0.5 * erfc(-(clearance / stdDev) / sqrt(2.0))

        // Movers can choose EITHER a 90° pivot turn OR pure translation (when both sides clear the corridors)
        let pivotProb = min(turnProb, widthProb)
        let pivotGap = (widthProb < turnProb) ? widthGap : clearance
        let pivotStd = (widthProb < turnProb) ? widthStd : stdDev

        let useSlide = bestSlide.prob > pivotProb
        let prob = useSlide ? bestSlide.prob : pivotProb
        let effectiveClearance = useSlide ? bestSlide.gap : pivotGap
        let effectiveStd = useSlide ? bestSlide.std : pivotStd

        let status: FitDecisionStatus
        if prob >= 0.99 {
            status = .pass
        } else if prob <= 0.01 {
            status = .fail
        } else {
            status = .marginalNeedsRemeasure
        }

        let summary = String(
            format: "过转角 %@ · 长度余量 %+.0f±%.0fmm · P=%.1f%%",
            status.rawValue.uppercased(),
            effectiveClearance * 1000,
            effectiveStd * 1000,
            prob * 100
        )
        return CorridorTurnAssessment(
            status: status,
            minClearanceMeters: effectiveClearance,
            clearanceStdMeters: effectiveStd,
            passProbability: prob,
            summaryText: summary
        )
    }

    // MARK: - 2D OBB SAT Helpers

    private static func makeOBB(for item: RoomObjectInstance, outerMultiplier: Double, includeSwing: Bool) -> OBB2D {
        let c = cos(item.yawRadians)
        let s = sin(item.yawRadians)
        let axisX = SIMD2<Double>(c, -s)
        let axisZ = SIMD2<Double>(s, c)
        let padW = outerMultiplier * item.widthStdMeters
        let padD = outerMultiplier * item.depthStdMeters
        let swing = includeSwing ? max(0.0, item.swingClearanceMeters) : 0.0

        // Extend front (+Z) by swing clearance when door/drawer open envelope is enabled.
        let centerShift = axisZ * (swing * 0.5)
        return OBB2D(
            center: SIMD2<Double>(item.xMeters, item.zMeters) + centerShift,
            axisX: axisX,
            axisZ: axisZ,
            halfW: max(0.005, item.widthMeters * 0.5 + padW),
            halfD: max(0.005, item.depthMeters * 0.5 + padD + swing * 0.5)
        )
    }

    private static func obbCorners(_ b: OBB2D) -> [SIMD2<Double>] {
        let dx = b.axisX * b.halfW
        let dz = b.axisZ * b.halfD
        return [b.center - dx - dz, b.center + dx - dz, b.center + dx + dz, b.center - dx + dz]
    }

    private static func obbExceedsPolygonOutset(_ b: OBB2D, polygon: [SIMD2<Double>], outsetMargin: Double) -> Bool {
        guard polygon.count >= 3 else { return false }
        let corners = obbCorners(b)
        if !pointInPolygon(b.center, polygon: polygon),
            distanceToPolygonBoundary(b.center, polygon: polygon) > outsetMargin
        {
            return true
        }
        for pt in corners {
            if !pointInPolygon(pt, polygon: polygon),
                distanceToPolygonBoundary(pt, polygon: polygon) > outsetMargin
            {
                return true
            }
        }
        // Sample along every OBB edge (handles inward concave notches poking through the middle of a wide cabinet!)
        for i in 0..<4 {
            let a = corners[i]
            let c = corners[(i + 1) % 4]
            let edgeLen = simd_distance(a, c)
            let steps = max(8, min(64, Int(ceil(edgeLen / 0.015))))
            for s in 1..<steps {
                let t = Double(s) / Double(steps)
                let p = a + (c - a) * t
                if !pointInPolygon(p, polygon: polygon),
                    distanceToPolygonBoundary(p, polygon: polygon) > outsetMargin
                {
                    return true
                }
            }
        }
        return false
    }

    private static func obbViolatesPolygon(_ b: OBB2D, polygon: [SIMD2<Double>], insetMargin: Double) -> Bool {
        guard polygon.count >= 3 else { return false }
        let corners = obbCorners(b)
        // 1. Every corner must lie inside the room polygon and respect wall margin
        for pt in corners {
            if !pointInPolygon(pt, polygon: polygon) {
                return true
            }
            if insetMargin > 0 && distanceToPolygonBoundary(pt, polygon: polygon) < insetMargin {
                return true
            }
        }
        // 2. No OBB edge may cross a room wall segment OR approach closer than insetMargin (handles inward concave notches!)
        let n = polygon.count
        for i in 0..<4 {
            let a1 = corners[i]
            let a2 = corners[(i + 1) % 4]
            for j in 0..<n {
                let b1 = polygon[j]
                let b2 = polygon[(j + 1) % n]
                if segmentsProperlyIntersect(a1, a2, b1, b2) {
                    return true
                }
                if insetMargin > 0 {
                    let segDist = min(
                        min(pointToSegmentDistance(a1, b1, b2), pointToSegmentDistance(a2, b1, b2)),
                        min(pointToSegmentDistance(b1, a1, a2), pointToSegmentDistance(b2, a1, a2))
                    )
                    if segDist < insetMargin {
                        return true
                    }
                }
            }
        }
        return false
    }

    private static func pointToSegmentDistance(_ p: SIMD2<Double>, _ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double {
        let ab = b - a
        let lenSq = simd_dot(ab, ab)
        if lenSq < 1e-12 { return simd_distance(p, a) }
        let t = max(0.0, min(1.0, simd_dot(p - a, ab) / lenSq))
        return simd_distance(p, a + ab * t)
    }

    private static func pointInPolygon(_ p: SIMD2<Double>, polygon: [SIMD2<Double>]) -> Bool {
        var inside = false
        let n = polygon.count
        var j = n - 1
        for i in 0..<n {
            let pi = polygon[i]
            let pj = polygon[j]
            let intersects =
                ((pi.y > p.y) != (pj.y > p.y))
                && (p.x < (pj.x - pi.x) * (p.y - pi.y) / max(1e-12, abs(pj.y - pi.y)) * (pj.y > pi.y ? 1.0 : -1.0) + pi.x)
            if intersects { inside.toggle() }
            j = i
        }
        return inside
    }

    private static func distanceToPolygonBoundary(_ p: SIMD2<Double>, polygon: [SIMD2<Double>]) -> Double {
        var best = Double.greatestFiniteMagnitude
        let n = polygon.count
        for i in 0..<n {
            let a = polygon[i]
            let b = polygon[(i + 1) % n]
            let ab = b - a
            let lenSq = simd_length_squared(ab)
            let t = lenSq > 1e-12 ? max(0.0, min(1.0, simd_dot(p - a, ab) / lenSq)) : 0.0
            let proj = a + ab * t
            best = min(best, simd_distance(p, proj))
        }
        return best
    }

    private static func segmentsProperlyIntersect(
        _ a: SIMD2<Double>, _ b: SIMD2<Double>, _ c: SIMD2<Double>, _ d: SIMD2<Double>
    ) -> Bool {
        func cross(_ u: SIMD2<Double>, _ v: SIMD2<Double>) -> Double { u.x * v.y - u.y * v.x }
        let d1 = cross(d - c, a - c)
        let d2 = cross(d - c, b - c)
        let d3 = cross(b - a, c - a)
        let d4 = cross(b - a, d - a)
        return ((d1 > 1e-9 && d2 < -1e-9) || (d1 < -1e-9 && d2 > 1e-9))
            && ((d3 > 1e-9 && d4 < -1e-9) || (d3 < -1e-9 && d4 > 1e-9))
    }

    private static func obbIntersects(_ a: OBB2D, _ b: OBB2D) -> Bool {
        let axes = [a.axisX, a.axisZ, b.axisX, b.axisZ]
        let ca = obbCorners(a)
        let cb = obbCorners(b)
        for axis in axes {
            var minA = Double.greatestFiniteMagnitude, maxA = -Double.greatestFiniteMagnitude
            for p in ca {
                let proj = simd_dot(p, axis)
                minA = min(minA, proj)
                maxA = max(maxA, proj)
            }
            var minB = Double.greatestFiniteMagnitude, maxB = -Double.greatestFiniteMagnitude
            for p in cb {
                let proj = simd_dot(p, axis)
                minB = min(minB, proj)
                maxB = max(maxB, proj)
            }
            if maxA < minB || maxB < minA { return false }
        }
        return true
    }
}
