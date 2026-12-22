import Foundation
import simd

public struct ExportedReportSummary: Codable, Sendable {
    public var exportedAtISO8601: String
    public var title: String
    public var objectCount: Int
    public var items: [ExportedObjectMetrics]
}

public struct ExportedObjectMetrics: Codable, Sendable {
    public var name: String
    public var shapeKind: String
    public var widthMM: Double
    public var widthStdMM: Double
    public var heightMM: Double
    public var heightStdMM: Double
    public var depthMM: Double
    public var depthStdMM: Double
    public var depthObserved: Bool
    public var hasUnboundedUnknownFace: Bool
    public var rigidity: String
    public var surfaceOpticalKind: String
    public var positionMeters: [Double]
    public var yawDegrees: Double
}

/// Exports scanned single objects and full multi-object room plans to standard Wavefront `.obj`
/// (directly viewable in macOS Preview / Quick Look / Blender) and JSON metrology reports.
public enum RoomGeometryExporter {
    public static func exportAssetOBJ(
        asset: PersonalObjectAsset,
        shapeKind: FittedShapeKind = .box,
        cylinderRadiusMeters: Double = 0.0,
        depthObserved: Bool = true
    ) -> String {
        var lines: [String] = [
            "# RoomTwin 3D Asset Export (meters, right-handed Y-up)",
            "# Name: \(asset.name)",
            "# Shape: \(shapeKind.rawValue)",
            "# SurfaceOpticalKind: \(asset.surfaceOpticalKind.rawValue)",
            String(
                format: "# Dimensions: W=%.1f±%.1fmm H=%.1f±%.1fmm D=%.1f±%.1fmm (depthObserved=%@)",
                asset.primitive.widthMeters * 1000, asset.primitive.widthStdMeters * 1000,
                asset.primitive.heightMeters * 1000, asset.primitive.heightStdMeters * 1000,
                asset.primitive.depthMeters * 1000, asset.primitive.depthStdMeters * 1000,
                depthObserved ? "true" : "false"
            ),
            "o \(sanitizeIdentifier(asset.name))",
        ]

        var nextVertexIndex = 1
        switch shapeKind {
        case .planar:
            appendQuadSlab(
                to: &lines,
                nextVertexIndex: &nextVertexIndex,
                center: SIMD3<Double>(0, asset.primitive.heightMeters * 0.5, 0),
                yaw: 0,
                width: asset.primitive.widthMeters,
                height: asset.primitive.heightMeters,
                depth: max(0.004, depthObserved ? asset.primitive.depthMeters : 0.004)
            )
        case .cylinder:
            let radius = max(0.01, cylinderRadiusMeters > 0 ? cylinderRadiusMeters : asset.primitive.widthMeters * 0.5)
            let height = max(0.01, asset.primitive.heightMeters)
            appendCylinder(
                to: &lines,
                nextVertexIndex: &nextVertexIndex,
                center: SIMD3<Double>(0, height * 0.5, 0),
                radius: radius,
                height: height,
                segments: 32
            )
        default:
            appendQuadSlab(
                to: &lines,
                nextVertexIndex: &nextVertexIndex,
                center: SIMD3<Double>(0, asset.primitive.heightMeters * 0.5, 0),
                yaw: 0,
                width: max(0.01, asset.primitive.widthMeters),
                height: max(0.01, asset.primitive.heightMeters),
                depth: max(0.01, asset.primitive.depthMeters)
            )
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public static func exportRoomOBJ(
        room: RoomShellRecord,
        instances: [RoomObjectInstance],
        label: String = "MeasuredRoom"
    ) -> String {
        var lines: [String] = [
            "# RoomTwin Room Export (meters, right-handed Y-up)",
            "# Room: \(room.name) (\(String(format: "%.2fm x %.2fm x %.2fm", room.widthMeters, room.depthMeters, room.heightMeters)))",
            "# Objects: \(instances.count)",
        ]
        var nextV = 1

        // 1. Actual Room Polygon Floor & Extruded Wall Segments (supports L-shaped, U-shaped / 凹字形 corridors!)
        let poly = room.effectivePolygonXZ()
        if poly.count >= 3 {
            lines.append("o RoomFloor_\(sanitizeIdentifier(label))")
            let baseV = nextV
            for pt in poly {
                lines.append(String(format: "v %.5f 0.00000 %.5f", pt.x, pt.y))
            }
            // Ear-clipping triangulation so concave U-shaped / L-shaped corridor floors render 100% accurately in Quick Look!
            let tris = earClipTriangulate(poly)
            for (i0, i1, i2) in tris {
                lines.append("f \(baseV + i0) \(baseV + i1) \(baseV + i2)")
            }
            nextV += poly.count

            // Extrude every perimeter wall segment along the actual polygon
            let wallT = 0.04
            for i in 0..<poly.count {
                let a = poly[i]
                let b = poly[(i + 1) % poly.count]
                let segLen = simd_distance(a, b)
                guard segLen > 0.04 else { continue }
                let mid = (a + b) * 0.5
                let yaw = -atan2(b.y - a.y, b.x - a.x)
                lines.append("o RoomWall_\(i + 1)")
                appendQuadSlab(
                    to: &lines,
                    nextVertexIndex: &nextV,
                    center: SIMD3<Double>(mid.x, room.heightMeters * 0.5, mid.y),
                    yaw: yaw,
                    width: segLen,
                    height: room.heightMeters,
                    depth: wallT
                )
            }

            // Export marked doorway / window frame lintels as labeled objects
            for (oIdx, op) in room.openings.enumerated() where op.widthMeters > 0.05 {
                let mid = op.centerXZ
                let yaw = -atan2(op.endZ - op.startZ, op.endX - op.startX)
                lines.append("o Opening_\(oIdx + 1)_\(sanitizeIdentifier(op.label))")
                appendQuadSlab(
                    to: &lines,
                    nextVertexIndex: &nextV,
                    center: SIMD3<Double>(mid.x, op.floorOffsetMeters + op.heightMeters * 0.5, mid.y),
                    yaw: yaw,
                    width: op.widthMeters,
                    height: op.heightMeters,
                    depth: 0.08
                )
            }
        }

        // 3. All room furniture instances at their 4-DoF pose
        for (idx, item) in instances.enumerated() {
            lines.append("o Item_\(idx + 1)_\(sanitizeIdentifier(item.name))")
            appendQuadSlab(
                to: &lines,
                nextVertexIndex: &nextV,
                center: SIMD3<Double>(item.xMeters, item.yMeters + item.heightMeters * 0.5, item.zMeters),
                yaw: item.yawRadians,
                width: max(0.01, item.widthMeters),
                height: max(0.01, item.heightMeters),
                depth: max(0.008, item.depthMeters)
            )
        }

        return lines.joined(separator: "\n") + "\n"
    }

    public static func exportJSONReport(
        title: String,
        assets: [PersonalObjectAsset] = [],
        instances: [RoomObjectInstance] = []
    ) throws -> Data {
        var metrics: [ExportedObjectMetrics] = assets.map { a in
            ExportedObjectMetrics(
                name: a.name,
                shapeKind: a.category,
                widthMM: a.primitive.widthMeters * 1000,
                widthStdMM: a.primitive.widthStdMeters * 1000,
                heightMM: a.primitive.heightMeters * 1000,
                heightStdMM: a.primitive.heightStdMeters * 1000,
                depthMM: a.primitive.depthMeters * 1000,
                depthStdMM: a.primitive.depthStdMeters * 1000,
                depthObserved: a.primitive.depthMeters > 0.005,
                hasUnboundedUnknownFace: a.primitive.hasUnboundedUnknownFace,
                rigidity: a.rigidity.rawValue,
                surfaceOpticalKind: a.surfaceOpticalKind.rawValue,
                positionMeters: [a.primitive.centerWorld.x, a.primitive.centerWorld.y, a.primitive.centerWorld.z],
                yawDegrees: a.primitive.yawRadians * 180.0 / Double.pi
            )
        }
        metrics.append(
            contentsOf: instances.map { item in
                ExportedObjectMetrics(
                    name: item.name,
                    shapeKind: "room_instance",
                    widthMM: item.widthMeters * 1000,
                    widthStdMM: item.widthStdMeters * 1000,
                    heightMM: item.heightMeters * 1000,
                    heightStdMM: item.heightStdMeters * 1000,
                    depthMM: item.depthMeters * 1000,
                    depthStdMM: item.depthStdMeters * 1000,
                    depthObserved: item.depthMeters > 0.005,
                    hasUnboundedUnknownFace: item.hasUnboundedUnknownFace,
                    rigidity: item.rigidity.rawValue,
                    surfaceOpticalKind: item.surfaceOpticalKind.rawValue,
                    positionMeters: [item.xMeters, item.yMeters, item.zMeters],
                    yawDegrees: item.yawRadians * 180.0 / Double.pi
                )
            }
        )
        let summary = ExportedReportSummary(
            exportedAtISO8601: ISO8601DateFormatter().string(from: Date()),
            title: title,
            objectCount: metrics.count,
            items: metrics
        )
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try enc.encode(summary)
    }

    // MARK: - Primitives

    private static func appendQuadSlab(
        to lines: inout [String],
        nextVertexIndex: inout Int,
        center: SIMD3<Double>,
        yaw: Double,
        width: Double,
        height: Double,
        depth: Double
    ) {
        let hx = width * 0.5
        let hy = height * 0.5
        let hz = depth * 0.5
        let c = cos(yaw)
        let s = sin(yaw)
        let localCorners: [SIMD3<Double>] = [
            SIMD3(-hx, -hy, -hz), SIMD3(hx, -hy, -hz), SIMD3(hx, hy, -hz), SIMD3(-hx, hy, -hz),
            SIMD3(-hx, -hy, hz), SIMD3(hx, -hy, hz), SIMD3(hx, hy, hz), SIMD3(-hx, hy, hz),
        ]
        for p in localCorners {
            let wx = c * p.x + s * p.z + center.x
            let wy = p.y + center.y
            let wz = -s * p.x + c * p.z + center.z
            lines.append(String(format: "v %.5f %.5f %.5f", wx, wy, wz))
        }
        let b = nextVertexIndex
        let quads: [(Int, Int, Int, Int)] = [
            (b + 0, b + 3, b + 2, b + 1),  // -Z
            (b + 4, b + 5, b + 6, b + 7),  // +Z
            (b + 0, b + 1, b + 5, b + 4),  // -Y
            (b + 3, b + 7, b + 6, b + 2),  // +Y
            (b + 0, b + 4, b + 7, b + 3),  // -X
            (b + 1, b + 2, b + 6, b + 5),  // +X
        ]
        for q in quads {
            lines.append("f \(q.0) \(q.1) \(q.2) \(q.3)")
        }
        nextVertexIndex += 8
    }

    private static func appendCylinder(
        to lines: inout [String],
        nextVertexIndex: inout Int,
        center: SIMD3<Double>,
        radius: Double,
        height: Double,
        segments: Int
    ) {
        let hy = height * 0.5
        let b = nextVertexIndex
        // Bottom center (b), Top center (b+1)
        lines.append(String(format: "v %.5f %.5f %.5f", center.x, center.y - hy, center.z))
        lines.append(String(format: "v %.5f %.5f %.5f", center.x, center.y + hy, center.z))
        for i in 0..<segments {
            let a = (Double(i) / Double(segments)) * 2.0 * Double.pi
            let x = center.x + cos(a) * radius
            let z = center.z + sin(a) * radius
            lines.append(String(format: "v %.5f %.5f %.5f", x, center.y - hy, z))
            lines.append(String(format: "v %.5f %.5f %.5f", x, center.y + hy, z))
        }
        for i in 0..<segments {
            let next = (i + 1) % segments
            let bi = b + 2 + i * 2
            let ti = bi + 1
            let bn = b + 2 + next * 2
            let tn = bn + 1
            lines.append("f \(bi) \(ti) \(tn) \(bn)")  // side wall (outward CCW)
            lines.append("f \(b) \(bi) \(bn)")  // bottom cap (outward -Y)
            lines.append("f \(b + 1) \(tn) \(ti)")  // top cap (outward +Y)
        }
        nextVertexIndex += 2 + segments * 2
    }

    private static func sanitizeIdentifier(_ raw: String) -> String {
        let allowed = raw.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "_" }
        let s = String(allowed).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return s.isEmpty ? "Object" : s
    }

    /// Ear-clipping triangulation for simple concave 2D polygons (e.g. L-shaped / U-shaped corridors).
    private static func earClipTriangulate(_ rawPoly: [SIMD2<Double>]) -> [(Int, Int, Int)] {
        guard rawPoly.count >= 3 else { return [] }
        if rawPoly.count == 3 { return [(0, 1, 2)] }

        // Compute signed area to know winding direction (ensure CCW index order)
        var area2 = 0.0
        for i in 0..<rawPoly.count {
            let a = rawPoly[i]
            let b = rawPoly[(i + 1) % rawPoly.count]
            area2 += a.x * b.y - b.x * a.y
        }
        var indices = Array(0..<rawPoly.count)
        if area2 < 0 {
            indices.reverse()
        }

        func cross(_ a: SIMD2<Double>, _ b: SIMD2<Double>, _ c: SIMD2<Double>) -> Double {
            (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
        }
        func pointInTri(_ p: SIMD2<Double>, _ a: SIMD2<Double>, _ b: SIMD2<Double>, _ c: SIMD2<Double>) -> Bool {
            let c1 = cross(a, b, p)
            let c2 = cross(b, c, p)
            let c3 = cross(c, a, p)
            return c1 >= -1e-9 && c2 >= -1e-9 && c3 >= -1e-9
        }

        var tris: [(Int, Int, Int)] = []
        var guardCounter = indices.count * indices.count + 16
        while indices.count > 3 && guardCounter > 0 {
            guardCounter -= 1
            var earFound = false
            let n = indices.count
            for i in 0..<n {
                let iPrev = indices[(i - 1 + n) % n]
                let iCurr = indices[i]
                let iNext = indices[(i + 1) % n]
                let a = rawPoly[iPrev]
                let b = rawPoly[iCurr]
                let c = rawPoly[iNext]
                if cross(a, b, c) <= 1e-9 { continue }
                var containsOther = false
                for j in 0..<n {
                    let idx = indices[j]
                    if idx == iPrev || idx == iCurr || idx == iNext { continue }
                    if pointInTri(rawPoly[idx], a, b, c) {
                        containsOther = true
                        break
                    }
                }
                if !containsOther {
                    tris.append((iPrev, iCurr, iNext))
                    indices.remove(at: i)
                    earFound = true
                    break
                }
            }
            if !earFound { break }
        }
        if indices.count == 3 {
            tris.append((indices[0], indices[1], indices[2]))
        }
        return tris
    }
}
