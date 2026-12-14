import Foundation
import simd

/// GPU-ready colored 3D vertex for lines and live surface anchor points.
public struct OverlayColoredVertex: Sendable, Equatable {
    public var position: SIMD3<Float>
    public var color: SIMD4<Float>

    public init(position: SIMD3<Float>, color: SIMD4<Float>) {
        self.position = position
        self.color = color
    }
}

public struct LiveOverlayGeometry: Sendable {
    /// Pairwise line-segment vertices in world coordinates (count must be even).
    public var lineVertices: [OverlayColoredVertex]
    /// Live sampled surface points in world coordinates for instant visual deviation checks.
    public var pointVertices: [OverlayColoredVertex]

    public init(lineVertices: [OverlayColoredVertex] = [], pointVertices: [OverlayColoredVertex] = []) {
        self.lineVertices = lineVertices
        self.pointVertices = pointVertices
    }
}

/// Builds live 3D geometric overlay lines from a `PrimitiveBoxState`:
/// - Measured / user-measured faces -> crisp bright green / cyan-blue edges
/// - Inferred / unknown faces -> amber/purple diagonal cross-hatching so unverified surfaces stand out
/// - +/- 2-sigma Outer Uncertainty Shell -> translucent envelope that visibly shrinks as scans converge
/// - Optional virtual slot bounds for 4-state clearance preview
public enum PrimitiveOverlayGeometryBuilder {
    public static func build(
        primitive: PrimitiveBoxState?,
        sampledWorldPoints: [SIMD3<Float>] = [],
        virtualSlotWidthMeters: Double? = nil,
        virtualSlotDecision: FitDecisionStatus? = nil,
        gravityLevelRotation: simd_float4x4 = matrix_identity_float4x4,
        rulerEndpointsWorld: (SIMD3<Float>, SIMD3<Float>)? = nil,
        sideProfileFace: PrimitiveFace? = nil,
        translucentRelocalizeTint: Bool = false
    ) -> LiveOverlayGeometry {
        var lines: [OverlayColoredVertex] = []
        var points: [OverlayColoredVertex] = []

        // 1. Live sampled depth points (bright cyan-white dots so deviations from fitted lines are obvious)
        if !sampledWorldPoints.isEmpty {
            let ptColor = SIMD4<Float>(0.35, 0.95, 1.0, 0.85)
            points.reserveCapacity(min(sampledWorldPoints.count, 512))
            let strideStep = max(1, sampledWorldPoints.count / 512)
            for idx in stride(from: 0, to: sampledWorldPoints.count, by: strideStep) {
                points.append(OverlayColoredVertex(position: sampledWorldPoints[idx], color: ptColor))
            }
        }

        // 1b. Live 3D ruler calibration baseline + graduation ticks (when user places 2 endpoints)
        if let (rA, rB) = rulerEndpointsWorld {
            let rulerCol = SIMD4<Float>(1.0, 0.92, 0.15, 1.0)
            appendSegment(rA, rB, color: rulerCol, into: &lines)
            points.append(OverlayColoredVertex(position: rA, color: rulerCol))
            points.append(OverlayColoredVertex(position: rB, color: rulerCol))

            let span = rB - rA
            let len = simd_length(span)
            if len > 0.01 {
                let dir = span / len
                let upRef = abs(dir.y) < 0.9 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)
                let tickAxis = simd_normalize(simd_cross(dir, upRef))
                let tickHalf: Float = min(0.025, len * 0.08)
                for step in 0...6 {
                    let t = Float(step) / 6.0
                    let p = rA + span * t
                    let scale: Float = (step == 0 || step == 3 || step == 6) ? 1.4 : 0.75
                    appendSegment(p - tickAxis * (tickHalf * scale), p + tickAxis * (tickHalf * scale), color: rulerCol, into: &lines)
                }
            }
        }

        guard let prim = primitive, prim.initialized else {
            return LiveOverlayGeometry(lineVertices: lines, pointVertices: points)
        }

        let center = SIMD3<Float>(Float(prim.centerX), Float(prim.centerY), Float(prim.centerZ))
        let yawQ = simd_quatf(angle: Float(prim.yawRadians), axis: SIMD3<Float>(0, 1, 0))
        let rot = simd_float4x4(yawQ) * gravityLevelRotation

        func toWorld(_ local: SIMD3<Float>) -> SIMD3<Float> {
            let r = rot * SIMD4<Float>(local.x, local.y, local.z, 1.0)
            return center + SIMD3<Float>(r.x, r.y, r.z)
        }

        let hx = Float(prim.widthMeters * 0.5)
        let hy = Float(prim.heightMeters * 0.5)
        let hz = Float(prim.depthMeters * 0.5)

        // Inner core box corners in local coords
        let c: [SIMD3<Float>] = [
            SIMD3(-hx, -hy, -hz), SIMD3(hx, -hy, -hz),
            SIMD3(hx, hy, -hz), SIMD3(-hx, hy, -hz),
            SIMD3(-hx, -hy, hz), SIMD3(hx, -hy, hz),
            SIMD3(hx, hy, hz), SIMD3(-hx, hy, hz),
        ].map(toWorld)

        // Face descriptors: (face, cornerIndices[4])
        let faceQuads: [(PrimitiveFace, [Int])] = [
            (.rightPosX, [1, 5, 6, 2]),
            (.leftNegX, [4, 0, 3, 7]),
            (.topPosY, [3, 2, 6, 7]),
            (.bottomNegY, [4, 5, 1, 0]),
            (.frontPosZ, [4, 5, 6, 7]),
            (.backNegZ, [0, 1, 2, 3]),
        ]

        let faceByKey = Dictionary(uniqueKeysWithValues: prim.faces.map { ($0.face, $0) })

        // Draw each face's perimeter colored by its observability state, plus diagonal hatching for unverified faces.
        for (faceKey, q) in faceQuads {
            let state = faceByKey[faceKey]
            var color = colorForFace(state)
            if translucentRelocalizeTint {
                color = SIMD4<Float>(0.35, 0.82, 1.0, 0.65)
            }
            let p0 = c[q[0]], p1 = c[q[1]], p2 = c[q[2]], p3 = c[q[3]]

            appendSegment(p0, p1, color: color, into: &lines)
            appendSegment(p1, p2, color: color, into: &lines)
            appendSegment(p2, p3, color: color, into: &lines)
            appendSegment(p3, p0, color: color, into: &lines)

            // Side-profile plane extension guide in bright magenta for bump / recess inspection.
            if sideProfileFace == faceKey {
                let guideCol = SIMD4<Float>(1.0, 0.20, 0.85, 0.95)
                let centerFace = (p0 + p1 + p2 + p3) * 0.25
                let uDir = simd_normalize(p1 - p0)
                let vDir = simd_normalize(p3 - p0)
                let extU = simd_length(p1 - p0) * 0.75
                let extV = simd_length(p3 - p0) * 0.75
                appendSegment(centerFace - uDir * extU, centerFace + uDir * extU, color: guideCol, into: &lines)
                appendSegment(centerFace - vDir * extV, centerFace + vDir * extV, color: guideCol, into: &lines)
            }

            // Cross-hatch unobserved / inferred / assumed / unknown faces so users never confuse guesses with measurements.
            if let obs = state?.observability, obs != .observed && obs != .userMeasured {
                let hatchColor = SIMD4<Float>(color.x, color.y, color.z, 0.55)
                appendSegment(p0, p2, color: hatchColor, into: &lines)
                appendSegment(p1, p3, color: hatchColor, into: &lines)
                // Extra diagonal ribs for clear visual hatching
                let m01 = (p0 + p1) * 0.5
                let m12 = (p1 + p2) * 0.5
                let m23 = (p2 + p3) * 0.5
                let m30 = (p3 + p0) * 0.5
                appendSegment(m01, m12, color: hatchColor, into: &lines)
                appendSegment(m23, m30, color: hatchColor, into: &lines)
            }
        }

        // 2. +/- 2-sigma Outer Uncertainty Shell (visibly contracts as auto-capture gathers new angles)
        let padX = min(0.12, Float(prim.widthStdMeters * 2.0))
        let padY = min(0.12, Float(prim.heightStdMeters * 2.0))
        let padZ = min(0.12, Float(prim.depthStdMeters * 2.0))
        let ox = hx + padX
        let oy = hy + padY
        let oz = hz + padZ
        let o: [SIMD3<Float>] = [
            SIMD3(-ox, -oy, -oz), SIMD3(ox, -oy, -oz),
            SIMD3(ox, oy, -oz), SIMD3(-ox, oy, -oz),
            SIMD3(-ox, -oy, oz), SIMD3(ox, -oy, oz),
            SIMD3(ox, oy, oz), SIMD3(-ox, oy, oz),
        ].map(toWorld)
        let shellColor = SIMD4<Float>(0.25, 0.85, 1.0, 0.40)
        let cubeEdges: [(Int, Int)] = [
            (0, 1), (1, 2), (2, 3), (3, 0),
            (4, 5), (5, 6), (6, 7), (7, 4),
            (0, 4), (1, 5), (2, 6), (3, 7),
        ]
        for (a, b) in cubeEdges {
            appendSegment(o[a], o[b], color: shellColor, into: &lines)
        }

        // 3. Optional virtual target slot walls (left & right boundary planes for 4-state fit preview)
        if let slotW = virtualSlotWidthMeters, slotW > 0.05 {
            let sx = Float(slotW * 0.5)
            let sy = hy + 0.08
            let sz = hz + 0.06
            let slotColor: SIMD4<Float>
            switch virtualSlotDecision {
            case .pass: slotColor = SIMD4<Float>(0.15, 0.98, 0.45, 0.90)
            case .fail: slotColor = SIMD4<Float>(1.0, 0.25, 0.25, 0.95)
            case .marginalNeedsRemeasure: slotColor = SIMD4<Float>(1.0, 0.82, 0.15, 0.92)
            case .blockedByUnknown, .none: slotColor = SIMD4<Float>(0.78, 0.40, 1.0, 0.92)
            }
            for sign in [Float(-1.0), Float(1.0)] {
                let x = sign * sx
                let w0 = toWorld(SIMD3(x, -sy, -sz))
                let w1 = toWorld(SIMD3(x, -sy, sz))
                let w2 = toWorld(SIMD3(x, sy, sz))
                let w3 = toWorld(SIMD3(x, sy, -sz))
                appendSegment(w0, w1, color: slotColor, into: &lines)
                appendSegment(w1, w2, color: slotColor, into: &lines)
                appendSegment(w2, w3, color: slotColor, into: &lines)
                appendSegment(w3, w0, color: slotColor, into: &lines)
            }
        }

        return LiveOverlayGeometry(lineVertices: lines, pointVertices: points)
    }

    private static func colorForFace(_ state: PrimitiveFaceState?) -> SIMD4<Float> {
        guard let state else { return SIMD4<Float>(0.95, 0.72, 0.20, 0.85) }
        switch state.observability {
        case .observed:
            return SIMD4<Float>(0.15, 0.98, 0.52, 1.0)  // Bright green: directly measured
        case .userMeasured:
            return SIMD4<Float>(0.20, 0.72, 1.0, 1.0)  // Crisp blue: ruler/tape authoritative
        case .constrained:
            return SIMD4<Float>(0.40, 0.92, 0.82, 0.95)
        case .inferred, .userAssumed:
            return SIMD4<Float>(1.0, 0.68, 0.15, 0.90)  // Amber: inferred / assumed hypothesis
        case .unknown:
            return SIMD4<Float>(0.80, 0.35, 1.0, 0.95)  // Purple: unbounded unknown (blocks fit)
        }
    }

    private static func appendSegment(_ a: SIMD3<Float>, _ b: SIMD3<Float>, color: SIMD4<Float>, into out: inout [OverlayColoredVertex]) {
        out.append(OverlayColoredVertex(position: a, color: color))
        out.append(OverlayColoredVertex(position: b, color: color))
    }
}
