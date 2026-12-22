import ARKit
import Foundation
import RoomTwinCore
import simd

/// Stores one ARMeshAnchor's extracted world-space geometry for fast 60 FPS occlusion,
/// clean crease/contour extraction, and dynamic growing surface/object segmentation.
private struct CachedMeshChunk {
    var vertices: [SIMD3<Float>]
    var triangles: [(Int, Int, Int)]
    var faceNormals: [SIMD3<Float>]
    var faceCentroids: [SIMD3<Float>]
    /// Pairwise edge vertex indices + whether the edge is a sharp crease/boundary.
    var edges: [(Int, Int, Bool)]
    var boundsCenter: SIMD3<Float>
    var boundsRadius: Float
}

public struct LiveSurfaceRenderBatch: Sendable {
    public var occluderTriangles: [SIMD3<Float>]
    public var surfaceEdgeLines: [OverlayColoredVertex]
    public var scannedTriangleCount: Int
    public var selectedPointCount: Int
}

public struct BrushStrokeRecord: Sendable {
    public var center: SIMD3<Float>
    public var normal: SIMD3<Float>
    public var radius: Float
    public var isErase: Bool
}

/// Real scanned LiDAR surface triangle mesh for an object (preserves true 3D surface relief / tabletop items).
public struct RealScannedTriangleMesh: Sendable {
    public var localVertices: [SIMD3<Float>]
    public var worldVertices: [SIMD3<Float>]
    public var normals: [SIMD3<Float>]
    public var indices: [UInt32]

    public init(
        localVertices: [SIMD3<Float>] = [],
        worldVertices: [SIMD3<Float>] = [],
        normals: [SIMD3<Float>] = [],
        indices: [UInt32] = []
    ) {
        self.localVertices = localVertices
        self.worldVertices = worldVertices
        self.normals = normals
        self.indices = indices
    }

    public var isEmpty: Bool { indices.count < 3 }
}

/// Manages real-time ARKit LiDAR Scene Reconstruction meshes (`ARMeshAnchor`) and Simulator demo meshes.
/// Supports three intuitive scoping methods without fixed-radius single-point cutoffs:
/// 1. Brush Paint (default): hold to spray-paint any real surface (full 2m door, 3 sides of a shoe cabinet, or a cylinder).
/// 2. Quick 2-Corner Box: tap 2 opposite corners with the reticle; extracts only surface triangles inside those bounds.
/// 3. Precision 3-Corner Prism: tap 2 base/front corners + 1 height/depth corner.
@MainActor
public final class LiveSurfaceMeshManager {
    private var chunks: [UUID: CachedMeshChunk] = [:]
    private var totalTriangleCount: Int = 0

    // Persistent brush selection stored as 6cm spatial voxels + stroke history (paint & erase) for instant Undo.
    private struct PaintStrokeDelta {
        var isErase: Bool
        var voxels: [VoxelKey]
    }
    private var paintedVoxels: Set<VoxelKey> = []
    private var strokeHistory: [PaintStrokeDelta] = []
    private let paintVoxelSizeMeters: Float = 0.06

    public init() {}

    public func clearAll() {
        chunks.removeAll()
        totalTriangleCount = 0
        clearPaintSelection()
    }

    public func clearPaintSelection() {
        paintedVoxels.removeAll()
        strokeHistory.removeAll()
    }

    public var paintedVoxelCount: Int { paintedVoxels.count }
    public var canUndoPaintStroke: Bool { strokeHistory.contains { !$0.voxels.isEmpty } }
    public var scannedTriangleCount: Int { totalTriangleCount }

    public func beginNewPaintStroke(isErase: Bool = false) {
        strokeHistory.append(PaintStrokeDelta(isErase: isErase, voxels: []))
        if strokeHistory.count > 40 {
            strokeHistory.removeFirst()
        }
    }

    /// Paints or erases real scanned surface voxels within `radius` of `worldPos` (respecting normal similarity
    /// when `respectSurfaceNormal` is true so painting a door doesn't spill onto a perpendicular wall).
    @discardableResult
    public func paintSurfaceAt(
        worldPos: SIMD3<Float>,
        surfaceNormal: SIMD3<Float>,
        radiusMeters: Float,
        isErase: Bool,
        respectSurfaceNormal: Bool = false
    ) -> Int {
        let r = max(0.05, radiusMeters)
        let rSq = r * r
        let refN = simd_length(surfaceNormal) > 1e-4 ? simd_normalize(surfaceNormal) : SIMD3<Float>(0, 0, 1)
        var touchedCount = 0

        if strokeHistory.isEmpty || strokeHistory[strokeHistory.count - 1].isErase != isErase {
            beginNewPaintStroke(isErase: isErase)
        }

        // Paint or erase directly from live mesh triangles near the reticle brush.
        for chunk in chunks.values {
            if simd_distance(chunk.boundsCenter, worldPos) > r + chunk.boundsRadius + 0.15 {
                continue
            }
            for (tIdx, _) in chunk.triangles.enumerated() {
                let fc = chunk.faceCentroids[tIdx]
                if simd_distance_squared(fc, worldPos) > rSq { continue }
                if respectSurfaceNormal {
                    let fn = chunk.faceNormals[tIdx]
                    if abs(simd_dot(fn, refN)) < 0.72 { continue }
                }
                let vk = voxelKey(for: fc)
                if isErase {
                    if paintedVoxels.remove(vk) != nil {
                        strokeHistory[strokeHistory.count - 1].voxels.append(vk)
                        touchedCount += 1
                    }
                } else {
                    if paintedVoxels.insert(vk).inserted {
                        strokeHistory[strokeHistory.count - 1].voxels.append(vk)
                        touchedCount += 1
                    }
                }
            }
        }

        // Always mark/erase the reticle hit voxel itself so painting works smoothly even before mesh finalizes a corner.
        let centerKey = voxelKey(for: worldPos)
        if isErase {
            if paintedVoxels.remove(centerKey) != nil {
                strokeHistory[strokeHistory.count - 1].voxels.append(centerKey)
                touchedCount += 1
            }
        } else if paintedVoxels.insert(centerKey).inserted {
            strokeHistory[strokeHistory.count - 1].voxels.append(centerKey)
            touchedCount += 1
        }
        return touchedCount
    }

    public func undoLastPaintStroke() {
        while let last = strokeHistory.popLast() {
            if last.voxels.isEmpty { continue }
            if last.isErase {
                for k in last.voxels {
                    paintedVoxels.insert(k)
                }
            } else {
                for k in last.voxels {
                    paintedVoxels.remove(k)
                }
            }
            return
        }
    }

    /// Pre-paints the entire synthetic demo mesh in Simulator so the full closed loop can be tested immediately.
    public func paintAllDemoChunks() {
        clearPaintSelection()
        beginNewPaintStroke(isErase: false)
        for chunk in chunks.values {
            for fc in chunk.faceCentroids {
                let vk = voxelKey(for: fc)
                if paintedVoxels.insert(vk).inserted {
                    strokeHistory[strokeHistory.count - 1].voxels.append(vk)
                }
            }
        }
    }

    /// Collects all real mesh surface points currently painted by the user's brush.
    /// When `excludeBackgroundWallAndFloor` is true (default for 3D furniture like cabinets against walls),
    /// automatically detects room-scale background walls & floor continuing outside the painted object
    /// and strips stray wall/floor brush bleed BEFORE box fitting!
    public func collectBrushPaintedPoints(excludeBackgroundWallAndFloor: Bool = true) -> [SIMD3<Double>] {
        guard !paintedVoxels.isEmpty, !chunks.isEmpty else { return [] }

        var rawPoints: [(pos: SIMD3<Float>, normal: SIMD3<Float>)] = []
        rawPoints.reserveCapacity(1400)
        var minPainted = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var maxPainted = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)

        for chunk in chunks.values {
            for (tIdx, tri) in chunk.triangles.enumerated() {
                let fc = chunk.faceCentroids[tIdx]
                guard isPointPainted(fc) else { continue }
                let n = chunk.faceNormals[tIdx]
                let p0 = chunk.vertices[tri.0]
                rawPoints.append((p0, n))
                minPainted = simd_min(minPainted, p0)
                maxPainted = simd_max(maxPainted, p0)
                if rawPoints.count < 1800 {
                    let p1 = chunk.vertices[tri.1]
                    rawPoints.append((p1, n))
                }
            }
        }
        guard !rawPoints.isEmpty else { return [] }

        if !excludeBackgroundWallAndFloor || rawPoints.count < 30 {
            return Self.downsamplePoints(
                rawPoints.map { SIMD3<Double>(Double($0.pos.x), Double($0.pos.y), Double($0.pos.z)) },
                maxCount: 950
            )
        }

        // 1. Estimate true room floor elevation near painted object to strip stray floor bleed (< +2.5cm)
        let centerPainted = (minPainted + maxPainted) * 0.5
        let floorY = estimateNearestFloorY(near: centerPainted)

        // 2. Detect large room-scale background wall planes that continue far OUTSIDE the painted selection!
        // Any vertical plane with >= 60 unpainted triangles extending > 0.45m outside the painted box is a room wall.
        struct WallPlane {
            let normal: SIMD3<Float>
            let d: Float  // dot(n, p)
        }
        var unpaintedWallSamples: [(p: SIMD3<Float>, n: SIMD3<Float>)] = []
        for chunk in chunks.values {
            if simd_distance(chunk.boundsCenter, centerPainted) > 3.5 + chunk.boundsRadius { continue }
            for (tIdx, _) in chunk.triangles.enumerated() {
                let n = chunk.faceNormals[tIdx]
                guard abs(n.y) < 0.25 else { continue }
                let fc = chunk.faceCentroids[tIdx]
                if isPointPainted(fc) { continue }
                let outsideBox =
                    fc.x < minPainted.x - 0.12 || fc.x > maxPainted.x + 0.12
                    || fc.y > maxPainted.y + 0.18
                    || fc.z < minPainted.z - 0.12 || fc.z > maxPainted.z + 0.12
                if outsideBox && simd_distance(fc, centerPainted) < 3.2 {
                    unpaintedWallSamples.append((fc, simd_normalize(SIMD3<Float>(n.x, 0, n.z))))
                }
            }
        }

        // Bucket unpainted background wall samples by (angleBin 15°, offsetBin 8cm) and track architectural extent
        // so ONLY true room-scale background walls (extending well above the cabinet or >= 2.2m wide) are stripped,
        // NEVER an unpainted continuation of the cabinet's own front or side panel!
        struct WallBucket {
            var nSum: SIMD3<Float> = .zero
            var dSum: Float = 0
            var count: Int = 0
            var minY: Float = .greatestFiniteMagnitude
            var maxY: Float = -.greatestFiniteMagnitude
            var minU: Float = .greatestFiniteMagnitude
            var maxU: Float = -.greatestFiniteMagnitude
        }
        var wallBuckets: [Int: WallBucket] = [:]
        for s in unpaintedWallSamples {
            var n = s.n
            // Canonicalize normal hemisphere so +n and -n map to same wall plane
            if n.x < 0 || (abs(n.x) < 1e-4 && n.z < 0) { n = -n }
            let ang = atan2(n.z, n.x)  // [-pi/2, pi/2]
            let angBin = Int(floor((ang + Float.pi * 0.5) / (Float.pi / 12.0)))
            let d = simd_dot(n, s.p)
            let dBin = Int(floor(d / 0.08))
            let key = angBin * 10000 + dBin
            let tangent = SIMD3<Float>(-n.z, 0, n.x)
            let uCoord = simd_dot(tangent, s.p)
            var cur = wallBuckets[key] ?? WallBucket()
            cur.nSum += n
            cur.dSum += d
            cur.count += 1
            cur.minY = min(cur.minY, s.p.y)
            cur.maxY = max(cur.maxY, s.p.y)
            cur.minU = min(cur.minU, uCoord)
            cur.maxU = max(cur.maxU, uCoord)
            wallBuckets[key] = cur
        }
        let backgroundWalls: [WallPlane] = wallBuckets.values.compactMap { b in
            guard b.count >= 45, simd_length(b.nSum) > 1e-3 else { return nil }
            let wallHeightSpan = b.maxY - b.minY
            let wallHorizSpan = b.maxU - b.minU
            let extendsAboveObject = b.maxY > maxPainted.y + 0.35
            guard extendsAboveObject || wallHeightSpan >= 1.65 || wallHorizSpan >= 2.20 else {
                return nil
            }
            let n = simd_normalize(b.nSum)
            return WallPlane(normal: n, d: b.dSum / Float(b.count))
        }

        // Filter out stray painted floor triangles & background wall bleed triangles
        var filtered: [SIMD3<Double>] = []
        filtered.reserveCapacity(rawPoints.count)
        for item in rawPoints {
            if let fy = floorY, item.normal.y > 0.85, item.pos.y < fy + 0.028 {
                continue
            }
            var onBackgroundWall = false
            if abs(item.normal.y) < 0.35 {
                let pn = simd_normalize(SIMD3<Float>(item.normal.x, 0, item.normal.z))
                for wall in backgroundWalls {
                    if abs(simd_dot(pn, wall.normal)) > 0.90 && abs(simd_dot(wall.normal, item.pos) - wall.d) < 0.045 {
                        onBackgroundWall = true
                        break
                    }
                }
            }
            if !onBackgroundWall {
                filtered.append(SIMD3<Double>(Double(item.pos.x), Double(item.pos.y), Double(item.pos.z)))
            }
        }

        // Safety guard: never drop everything if user explicitly painted a flat wall/door
        let finalPts =
            filtered.count >= 24
            ? filtered
            : rawPoints.map { SIMD3<Double>(Double($0.pos.x), Double($0.pos.y), Double($0.pos.z)) }
        return Self.downsamplePoints(finalPts, maxCount: 950)
    }

    /// Collects all real mesh surface points strictly inside a 2-corner or 3-corner user-defined prism
    /// (zero single-point radius cutoff, zero adjacent wall/floor leakage!).
    public func collectPointsInCorners(
        corners: [SIMD3<Float>],
        cameraWorldPos: SIMD3<Float>,
        requestedKind: FittedShapeKind
    ) -> [SIMD3<Double>] {
        guard corners.count >= 2, !chunks.isEmpty else { return [] }
        let c0 = corners[0]
        let c1 = corners[1]
        let span = c1 - c0
        let horizSpan = SIMD3<Float>(span.x, 0, span.z)
        let horizLen = simd_length(horizSpan)
        guard horizLen > 0.04 || abs(span.y) > 0.04 else { return [] }

        let axisU: SIMD3<Float>
        let axisW: SIMD3<Float>
        if horizLen > 0.04 {
            axisU = horizSpan / horizLen
            axisW = SIMD3<Float>(-axisU.z, 0, axisU.x)
        } else {
            let toCam = SIMD3<Float>(cameraWorldPos.x - c0.x, 0, cameraWorldPos.z - c0.z)
            let fwd = simd_length(toCam) > 1e-4 ? simd_normalize(toCam) : SIMD3<Float>(0, 0, 1)
            axisW = fwd
            axisU = SIMD3<Float>(fwd.z, 0, -fwd.x)
        }

        let origin = c0
        var uMin: Float = 0, uMax: Float = horizLen
        var yMin = min(c0.y, c1.y)
        var yMax = max(c0.y, c1.y)
        var wMin: Float = -0.14
        var wMax: Float = 0.14

        let markedCornersAreHorizontal: Bool
        if corners.count >= 3 {
            // Precision 3-point mode: corner 2 explicitly specifies depth or height extent!
            let d2 = corners[2] - origin
            let u2 = simd_dot(d2, axisU)
            let w2 = simd_dot(d2, axisW)
            uMin = min(uMin, u2)
            uMax = max(uMax, u2)
            yMin = min(yMin, corners[2].y)
            yMax = max(yMax, corners[2].y)
            markedCornersAreHorizontal = (yMax - yMin) < 0.08
            if abs(w2) > 0.05 {
                wMin = min(0, w2) - 0.04
                wMax = max(0, w2) + 0.04
            } else {
                wMin = -0.20
                wMax = 0.20
            }
        } else if requestedKind == .planar {
            // 2-point Door / Wall / Tabletop mode: tight ±10cm normal slab, exact corner bounds.
            wMin = -0.10
            wMax = 0.10
            markedCornersAreHorizontal = (yMax - yMin) < 0.08
            if yMax - yMin < 0.12 {
                // Horizontal tabletop marked by 2 diagonal corners in XZ -> use AABB in world XZ.
                let minX = min(c0.x, c1.x) - 0.03
                let maxX = max(c0.x, c1.x) + 0.03
                let minZ = min(c0.z, c1.z) - 0.03
                let maxZ = max(c0.z, c1.z) + 0.03
                return collectWorldAABBPoints(
                    minP: SIMD3<Float>(minX, yMin - 0.08, minZ),
                    maxP: SIMD3<Float>(maxX, yMax + 0.08, maxZ)
                )
            }
        } else {
            // Quick 2-point 3D object mode (shoe cabinet, cylinder, table):
            // If corners span horizontally, expand depth symmetrically by 0.6x width; auto-include height if flat.
            markedCornersAreHorizontal = (yMax - yMin) < 0.08
            let autoDepth = max(0.28, min(0.85, horizLen * 0.65))
            wMin = -autoDepth
            wMax = autoDepth
            if yMax - yMin < 0.12 {
                yMax = yMin + 1.60
            }
        }

        let padU: Float = 0.03
        let padY: Float = 0.03
        var out: [SIMD3<Double>] = []
        out.reserveCapacity(900)

        for chunk in chunks.values {
            for (tIdx, tri) in chunk.triangles.enumerated() {
                let fc = chunk.faceCentroids[tIdx]
                let rel = fc - origin
                let u = simd_dot(rel, axisU)
                let w = simd_dot(rel, axisW)
                if u < uMin - padU || u > uMax + padU { continue }
                if fc.y < yMin - padY || fc.y > yMax + padY { continue }
                if w < wMin || w > wMax { continue }
                // Exclude flat floor right at the bottom edge ONLY when corners span vertical 3D height
                // (never strip a horizontal tabletop/shelf whose marked corners lie at the same elevation!).
                if requestedKind != .planar && !markedCornersAreHorizontal && fc.y < yMin + 0.015 && abs(chunk.faceNormals[tIdx].y) > 0.85 {
                    continue
                }
                let p0 = chunk.vertices[tri.0]
                out.append(SIMD3<Double>(Double(p0.x), Double(p0.y), Double(p0.z)))
                if out.count < 1600 {
                    let p1 = chunk.vertices[tri.1]
                    out.append(SIMD3<Double>(Double(p1.x), Double(p1.y), Double(p1.z)))
                }
            }
        }
        return Self.downsamplePoints(out, maxCount: 950)
    }

    /// Exports clean centered contour line segments of the selected object for the interactive 3D Finished Preview card!
    public func extractSelectedObjectPreviewContours(
        corners: [SIMD3<Float>],
        useBrushSelection: Bool,
        centerWorld: SIMD3<Float>,
        cutPredicate: ((SIMD3<Double>) -> Bool)? = nil
    ) -> [(SIMD3<Float>, SIMD3<Float>)] {
        var segs: [(SIMD3<Float>, SIMD3<Float>)] = []
        segs.reserveCapacity(600)
        for chunk in chunks.values {
            for edge in chunk.edges where edge.2 {
                if segs.count >= 800 { break }
                let p0 = chunk.vertices[edge.0]
                let p1 = chunk.vertices[edge.1]
                let mid = (p0 + p1) * 0.5
                if let cutPredicate {
                    let p0D = SIMD3<Double>(Double(p0.x), Double(p0.y), Double(p0.z))
                    let p1D = SIMD3<Double>(Double(p1.x), Double(p1.y), Double(p1.z))
                    let midD = SIMD3<Double>(Double(mid.x), Double(mid.y), Double(mid.z))
                    if !(cutPredicate(midD) && cutPredicate(p0D) && cutPredicate(p1D)) {
                        continue
                    }
                }
                let included: Bool
                if useBrushSelection {
                    included = isPointPainted(mid)
                } else if corners.count >= 2 {
                    let minC = corners.reduce(SIMD3<Float>(repeating: .greatestFiniteMagnitude), simd_min) - SIMD3<Float>(repeating: 0.35)
                    let maxC = corners.reduce(SIMD3<Float>(repeating: -.greatestFiniteMagnitude), simd_max) + SIMD3<Float>(repeating: 0.35)
                    included =
                        mid.x >= minC.x && mid.x <= maxC.x && mid.y >= minC.y && mid.y <= maxC.y && mid.z >= minC.z && mid.z <= maxC.z
                } else {
                    included = false
                }
                if included {
                    segs.append((p0 - centerWorld, p1 - centerWorld))
                }
            }
        }
        return segs
    }

    /// Extracts the real LiDAR triangle mesh for the scoped object (preserving genuine 3D surface relief & tabletop items!).
    /// Builds the exact oriented 2-point or 3-point selection prism filter shared across fitting,
    /// preview contour extraction, and real scanned triangle-mesh extraction!
    private func makeCornerSelectionFilter(
        corners: [SIMD3<Float>],
        cameraWorldPos: SIMD3<Float>,
        requestedKind: FittedShapeKind
    ) -> ((SIMD3<Float>, SIMD3<Float>) -> Bool)? {
        guard corners.count >= 2 else { return nil }
        let c0 = corners[0]
        let c1 = corners[1]
        let span = c1 - c0
        let horizSpan = SIMD3<Float>(span.x, 0, span.z)
        let horizLen = simd_length(horizSpan)
        guard horizLen > 0.04 || abs(span.y) > 0.04 else { return nil }

        let axisU: SIMD3<Float>
        let axisW: SIMD3<Float>
        if horizLen > 0.04 {
            axisU = horizSpan / horizLen
            axisW = SIMD3<Float>(-axisU.z, 0, axisU.x)
        } else {
            let toCam = SIMD3<Float>(cameraWorldPos.x - c0.x, 0, cameraWorldPos.z - c0.z)
            let fwd = simd_length(toCam) > 1e-4 ? simd_normalize(toCam) : SIMD3<Float>(0, 0, 1)
            axisW = fwd
            axisU = SIMD3<Float>(fwd.z, 0, -fwd.x)
        }

        let origin = c0
        var uMin: Float = 0, uMax: Float = horizLen
        var yMin = min(c0.y, c1.y)
        var yMax = max(c0.y, c1.y)
        var wMin: Float = -0.14
        var wMax: Float = 0.14

        let markedCornersAreHorizontal: Bool
        if corners.count >= 3 {
            let d2 = corners[2] - origin
            let u2 = simd_dot(d2, axisU)
            let w2 = simd_dot(d2, axisW)
            uMin = min(uMin, u2)
            uMax = max(uMax, u2)
            yMin = min(yMin, corners[2].y)
            yMax = max(yMax, corners[2].y)
            markedCornersAreHorizontal = (yMax - yMin) < 0.08
            if abs(w2) > 0.05 {
                wMin = min(0, w2) - 0.04
                wMax = max(0, w2) + 0.04
            } else {
                wMin = -0.20
                wMax = 0.20
            }
        } else if requestedKind == .planar {
            wMin = -0.10
            wMax = 0.10
            markedCornersAreHorizontal = (yMax - yMin) < 0.08
            if yMax - yMin < 0.12 {
                let minX = min(c0.x, c1.x) - 0.03
                let maxX = max(c0.x, c1.x) + 0.03
                let minZ = min(c0.z, c1.z) - 0.03
                let maxZ = max(c0.z, c1.z) + 0.03
                let lowY = yMin - 0.08
                let highY = yMax + 0.08
                return { fc, _ in
                    fc.x >= minX && fc.x <= maxX && fc.y >= lowY && fc.y <= highY && fc.z >= minZ && fc.z <= maxZ
                }
            }
        } else {
            markedCornersAreHorizontal = (yMax - yMin) < 0.08
            let autoDepth = max(0.28, min(0.85, horizLen * 0.65))
            wMin = -autoDepth
            wMax = autoDepth
            if yMax - yMin < 0.12 {
                yMax = yMin + 1.60
            }
        }

        let padU: Float = 0.03
        let padY: Float = 0.03
        let capturedYMin = yMin
        let capturedYMax = yMax
        let capturedUMin = uMin
        let capturedUMax = uMax
        let capturedWMin = wMin
        let capturedWMax = wMax
        return { fc, fn in
            let rel = fc - origin
            let u = simd_dot(rel, axisU)
            let w = simd_dot(rel, axisW)
            if u < capturedUMin - padU || u > capturedUMax + padU { return false }
            if fc.y < capturedYMin - padY || fc.y > capturedYMax + padY { return false }
            if w < capturedWMin || w > capturedWMax { return false }
            if requestedKind != .planar && !markedCornersAreHorizontal && fc.y < capturedYMin + 0.015 && abs(fn.y) > 0.85 {
                return false
            }
            return true
        }
    }

    public func extractSelectedObjectTriangleMesh(
        corners: [SIMD3<Float>],
        useBrushSelection: Bool,
        centerWorld: SIMD3<Float>,
        yawRadians: Float,
        cameraWorldPos: SIMD3<Float> = .zero,
        requestedKind: FittedShapeKind = .auto,
        cutPredicate: ((SIMD3<Double>) -> Bool)? = nil
    ) -> RealScannedTriangleMesh {
        let cornerFilter =
            useBrushSelection
            ? nil
            : makeCornerSelectionFilter(corners: corners, cameraWorldPos: cameraWorldPos, requestedKind: requestedKind)
        var localVerts: [SIMD3<Float>] = []
        var worldVerts: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var indices: [UInt32] = []
        let simplificationThreshold = 48_000

        let c = cos(-yawRadians)
        let s = sin(-yawRadians)
        func toLocal(_ pW: SIMD3<Float>) -> SIMD3<Float> {
            let d = pW - centerWorld
            return SIMD3<Float>(c * d.x + s * d.z, d.y, -s * d.x + c * d.z)
        }
        func normToLocal(_ nW: SIMD3<Float>) -> SIMD3<Float> {
            simd_normalize(SIMD3<Float>(c * nW.x + s * nW.z, nW.y, -s * nW.x + c * nW.z))
        }

        // Collect all selected triangles across EVERY chunk first (never truncate mid-dictionary!)
        var candidates: [(SIMD3<Float>, SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)] = []
        for chunk in chunks.values {
            for (tIdx, tri) in chunk.triangles.enumerated() {
                let fc = chunk.faceCentroids[tIdx]
                if let cutPredicate {
                    let v0 = chunk.vertices[tri.0]
                    let v1 = chunk.vertices[tri.1]
                    let v2 = chunk.vertices[tri.2]
                    let keep =
                        cutPredicate(SIMD3<Double>(Double(fc.x), Double(fc.y), Double(fc.z)))
                        && cutPredicate(SIMD3<Double>(Double(v0.x), Double(v0.y), Double(v0.z)))
                        && cutPredicate(SIMD3<Double>(Double(v1.x), Double(v1.y), Double(v1.z)))
                        && cutPredicate(SIMD3<Double>(Double(v2.x), Double(v2.y), Double(v2.z)))
                    if !keep { continue }
                }
                let included: Bool
                if useBrushSelection {
                    included = isPointPainted(fc)
                } else if let cornerFilter {
                    included = cornerFilter(fc, chunk.faceNormals[tIdx])
                } else {
                    included = false
                }
                guard included else { continue }
                candidates.append((chunk.vertices[tri.0], chunk.vertices[tri.1], chunk.vertices[tri.2], chunk.faceNormals[tIdx]))
            }
        }

        // Preserve 100% of original triangles up to the budget; if an extraordinarily dense scan exceeds it,
        // apply topology-preserving Rossignac-Borrel vertex clustering so the surface stays continuous without holes!
        if candidates.count <= simplificationThreshold {
            localVerts.reserveCapacity(candidates.count * 3)
            worldVerts.reserveCapacity(candidates.count * 3)
            normals.reserveCapacity(candidates.count * 3)
            indices.reserveCapacity(candidates.count * 3)

            for (p0, p1, p2, nWorld) in candidates {
                let nLocal = normToLocal(nWorld)
                let baseIdx = UInt32(localVerts.count)

                worldVerts.append(p0)
                worldVerts.append(p1)
                worldVerts.append(p2)
                localVerts.append(toLocal(p0))
                localVerts.append(toLocal(p1))
                localVerts.append(toLocal(p2))
                normals.append(nLocal)
                normals.append(nLocal)
                normals.append(nLocal)
                indices.append(baseIdx)
                indices.append(baseIdx + 1)
                indices.append(baseIdx + 2)
            }
        } else {
            var minB = SIMD3<Float>(repeating: Float.greatestFiniteMagnitude)
            var maxB = SIMD3<Float>(repeating: -Float.greatestFiniteMagnitude)
            for (p0, p1, p2, _) in candidates {
                minB = simd_min(minB, simd_min(p0, simd_min(p1, p2)))
                maxB = simd_max(maxB, simd_max(p0, simd_max(p1, p2)))
            }
            let diag = max(0.25, simd_length(maxB - minB))
            let scaleRatio = sqrt(Float(candidates.count) / Float(simplificationThreshold))
            let cellSize = max(0.010, (diag / 110.0) * scaleRatio)
            let invCell = 1.0 / cellSize

            struct VoxelKey: Hashable {
                let x: Int32
                let y: Int32
                let z: Int32
            }
            func voxelKey(_ p: SIMD3<Float>) -> VoxelKey {
                VoxelKey(
                    x: Int32(floor((p.x - minB.x) * invCell)),
                    y: Int32(floor((p.y - minB.y) * invCell)),
                    z: Int32(floor((p.z - minB.z) * invCell))
                )
            }

            var cellAccum: [VoxelKey: (posSum: SIMD3<Float>, normSum: SIMD3<Float>, count: Int)] = [:]
            cellAccum.reserveCapacity(candidates.count / 2)
            for (p0, p1, p2, nWorld) in candidates {
                for p in [p0, p1, p2] {
                    let k = voxelKey(p)
                    if var existing = cellAccum[k] {
                        existing.posSum += p
                        existing.normSum += nWorld
                        existing.count += 1
                        cellAccum[k] = existing
                    } else {
                        cellAccum[k] = (p, nWorld, 1)
                    }
                }
            }

            var keyToIndex: [VoxelKey: UInt32] = [:]
            keyToIndex.reserveCapacity(cellAccum.count)
            worldVerts.reserveCapacity(cellAccum.count)
            localVerts.reserveCapacity(cellAccum.count)
            normals.reserveCapacity(cellAccum.count)
            for (k, acc) in cellAccum {
                let idx = UInt32(worldVerts.count)
                keyToIndex[k] = idx
                let avgPos = acc.posSum / Float(max(1, acc.count))
                let avgNorm = simd_length(acc.normSum) > 1e-5 ? simd_normalize(acc.normSum) : SIMD3<Float>(0, 1, 0)
                worldVerts.append(avgPos)
                localVerts.append(toLocal(avgPos))
                normals.append(normToLocal(avgNorm))
            }

            var emittedTris: Set<SIMD3<UInt32>> = []
            emittedTris.reserveCapacity(min(candidates.count, simplificationThreshold))
            indices.reserveCapacity(min(candidates.count, simplificationThreshold) * 3)
            for (p0, p1, p2, _) in candidates {
                guard let i0 = keyToIndex[voxelKey(p0)],
                    let i1 = keyToIndex[voxelKey(p1)],
                    let i2 = keyToIndex[voxelKey(p2)],
                    i0 != i1, i1 != i2, i2 != i0
                else { continue }
                let triKey = SIMD3<UInt32>(i0, i1, i2)
                if emittedTris.insert(triKey).inserted {
                    indices.append(i0)
                    indices.append(i1)
                    indices.append(i2)
                }
            }
        }
        return RealScannedTriangleMesh(
            localVertices: localVerts,
            worldVertices: worldVerts,
            normals: normals,
            indices: indices
        )
    }

    /// Extracts true non-rectangular room footprint polygon (L-shaped, U-shaped / 凹字形, or curved) from live LiDAR triangles!
    public func extractRoomFootprint(style: RoomFootprintStyle) -> ExtractedRoomFootprint? {
        var floorPts: [SIMD3<Double>] = []
        var wallPts: [SIMD3<Double>] = []
        var wallNormals: [SIMD3<Double>] = []
        var allYs: [Double] = []
        floorPts.reserveCapacity(1500)
        wallPts.reserveCapacity(1500)
        wallNormals.reserveCapacity(1500)

        for chunk in chunks.values {
            for (tIdx, _) in chunk.triangles.enumerated() {
                let c = chunk.faceCentroids[tIdx]
                let n = chunk.faceNormals[tIdx]
                let pD = SIMD3<Double>(Double(c.x), Double(c.y), Double(c.z))
                allYs.append(pD.y)
                if n.y > 0.78 {
                    floorPts.append(pD)
                } else if abs(n.y) < 0.35 {
                    wallPts.append(pD)
                    wallNormals.append(SIMD3<Double>(Double(n.x), Double(n.y), Double(n.z)))
                }
            }
        }
        return RoomFootprintExtractor.extract(
            floorPointsWorld: floorPts,
            wallPointsWorld: wallPts,
            wallNormalsWorld: wallNormals,
            allYsWorld: allYs,
            style: style
        )
    }

    /// Finds the true lowest horizontal floor surface elevation near `nearWorldPos` (ignoring elevated tabletops/shelves).
    public func estimateNearestFloorY(near nearWorldPos: SIMD3<Float>) -> Float? {
        var floorYs: [Float] = []
        floorYs.reserveCapacity(512)
        for chunk in chunks.values {
            if simd_distance(chunk.boundsCenter, nearWorldPos) > 4.5 + chunk.boundsRadius { continue }
            for (tIdx, _) in chunk.triangles.enumerated() {
                let n = chunk.faceNormals[tIdx]
                guard n.y > 0.85 else { continue }
                let c = chunk.faceCentroids[tIdx]
                if hypot(c.x - nearWorldPos.x, c.z - nearWorldPos.z) <= 3.5 {
                    floorYs.append(c.y)
                }
            }
        }
        guard floorYs.count >= 6 else { return nil }
        // Select the lowest sufficiently supported 6 cm horizontal-plane cluster (matching RoomFootprintExtractor),
        // so dense elevated tabletop/shelf triangles NEVER lift the estimated floor elevation!
        let binSize: Float = 0.06
        var bins: [Int: [Float]] = [:]
        for y in floorYs {
            bins[Int(floor(y / binSize)), default: []].append(y)
        }
        for key in bins.keys.sorted() {
            var cluster = bins[key] ?? []
            if let above = bins[key + 1] {
                cluster.append(contentsOf: above)
            }
            if cluster.count >= 6 {
                cluster.sort()
                return cluster[cluster.count / 2]
            }
        }
        floorYs.sort()
        let idx = min(floorYs.count - 1, max(0, Int(Double(floorYs.count - 1) * 0.10)))
        return floorYs[idx]
    }

    /// Infers true doorway lintel (门头过梁) or window sill/header height directly from the vertical LiDAR wall slice
    /// between `startXZ` and `endXZ`, returning `heightObserved = false` if the upper wall hasn't been scanned yet!
    public func detectOpeningHeightFromWallSlice(
        kind: RoomOpeningKind,
        startWorld: SIMD3<Float>,
        endWorld: SIMD3<Float>,
        floorY: Float,
        ceilingY: Float,
        referencePointY: Float
    ) -> (baseY: Float, heightMeters: Float, heightObserved: Bool) {
        let span = SIMD3<Float>(endWorld.x - startWorld.x, 0, endWorld.z - startWorld.z)
        let width = simd_length(span)
        guard width >= 0.18 else {
            return (floorY, kind == .doorway ? 2.05 : 1.20, false)
        }
        let uAxis = span / width
        let nAxis = SIMD3<Float>(-uAxis.z, 0, uAxis.x)
        let midXZ = SIMD3<Float>((startWorld.x + endWorld.x) * 0.5, floorY, (startWorld.z + endWorld.z) * 0.5)

        let maxH = max(2.2, min(4.0, ceilingY - floorY))
        let binStep: Float = 0.05
        let numBins = max(10, Int(ceil(maxH / binStep)))
        var wallBinCounts = [Int](repeating: 0, count: numBins)
        var ceilingAboveCount = 0

        for chunk in chunks.values {
            if hypot(chunk.boundsCenter.x - midXZ.x, chunk.boundsCenter.z - midXZ.z) > width + chunk.boundsRadius + 0.6 {
                continue
            }
            for (tIdx, _) in chunk.triangles.enumerated() {
                let fc = chunk.faceCentroids[tIdx]
                let rel = SIMD3<Float>(fc.x - startWorld.x, fc.y - floorY, fc.z - startWorld.z)
                let u = simd_dot(SIMD3<Float>(rel.x, 0, rel.z), uAxis)
                if u < width * 0.16 || u > width * 0.84 { continue }
                let nDist = abs(simd_dot(SIMD3<Float>(rel.x, 0, rel.z), nAxis))
                if nDist > 0.16 { continue }

                let fn = chunk.faceNormals[tIdx]
                if fn.y < -0.70 && rel.y >= maxH - 0.18 {
                    ceilingAboveCount += 1
                    continue
                }
                // Count vertical wall triangles aligned with the opening wall plane
                guard abs(fn.y) < 0.35 else { continue }
                let hBin = Int(floor(rel.y / binStep))
                if hBin >= 0 && hBin < numBins {
                    wallBinCounts[hBin] += 1
                }
            }
        }

        if kind == .doorway {
            // Verify the lower passage band (0.35m..1.45m) is actually open/hollow rather than filled by a
            // closed door leaf! A closed door leaf continuously occupies the wall plane so automatic lintel
            // inference cannot tell where the header starts and must leave `heightObserved == false`.
            let lowerStart = min(numBins - 1, Int(floor(0.35 / binStep)))
            let lowerEnd = min(numBins, Int(floor(1.45 / binStep)))
            var lowerFilledBins = 0
            let lowerTotalBins = max(1, lowerEnd - lowerStart)
            for lb in lowerStart..<lowerEnd where wallBinCounts[lb] >= 2 {
                lowerFilledBins += 1
            }
            let passageAppearsClosed = Double(lowerFilledBins) / Double(lowerTotalBins) >= 0.35

            if !passageAppearsClosed {
                // Search upward from 1.55m for a real open->solid lintel transition across the doorway span
                let startBin = min(numBins - 1, Int(floor(1.55 / binStep)))
                var upperWallTriangles = 0
                for b in startBin..<numBins {
                    upperWallTriangles += wallBinCounts[b]
                    let localDensity = wallBinCounts[b] + (b + 1 < numBins ? wallBinCounts[b + 1] : 0)
                    let belowGapDensity =
                        (b >= 1 ? wallBinCounts[b - 1] : 0) + (b >= 2 ? wallBinCounts[b - 2] : 0)
                    if localDensity >= 3 && belowGapDensity <= 1 {
                        let lintelH = Float(b) * binStep
                        return (floorY, max(1.65, min(maxH, lintelH)), true)
                    }
                }
                // Only confirm a ceiling-height passage when genuine downward-facing ceiling coverage (>= 6 triangles)
                // spans above the open doorway with zero wall triangles in the lintel zone!
                if ceilingAboveCount >= 6 && upperWallTriangles == 0 && maxH >= 2.15 {
                    return (floorY, maxH, true)
                }
            }
            // Upper wall not scanned yet or door leaf is closed -> report assumed fallback height so AR draws
            // dashed top bar & asks user to look up or set height manually!
            return (floorY, min(maxH, 2.05), false)
        } else {
            // Window: search down from referenceY for solid sill wall and up for solid header wall
            let refRel = max(0.3, min(maxH - 0.2, referencePointY - floorY))
            let refBin = min(numBins - 1, max(1, Int(floor(refRel / binStep))))

            var foundSillRel: Float?
            for b in stride(from: refBin - 1, through: 0, by: -1) {
                if wallBinCounts[b] >= 2 {
                    foundSillRel = Float(b + 1) * binStep
                    break
                }
            }
            var foundHeaderRel: Float?
            for b in (refBin + 2)..<numBins {
                if wallBinCounts[b] >= 2 {
                    foundHeaderRel = Float(b) * binStep
                    break
                }
            }
            if let sill = foundSillRel, let hdr = foundHeaderRel, hdr - sill >= 0.35 {
                return (floorY + sill, hdr - sill, true)
            }
            let estBase = floorY + (foundSillRel ?? max(0.65, refRel - 0.45))
            let estH = min(maxH - (estBase - floorY), max(0.50, (foundHeaderRel ?? (estBase - floorY + 1.20)) - (estBase - floorY)))
            return (estBase, estH, false)
        }
    }

    private func collectWorldAABBPoints(minP: SIMD3<Float>, maxP: SIMD3<Float>) -> [SIMD3<Double>] {
        var out: [SIMD3<Double>] = []
        for chunk in chunks.values {
            for (tIdx, tri) in chunk.triangles.enumerated() {
                let fc = chunk.faceCentroids[tIdx]
                if fc.x < minP.x || fc.x > maxP.x || fc.y < minP.y || fc.y > maxP.y || fc.z < minP.z || fc.z > maxP.z {
                    continue
                }
                let p0 = chunk.vertices[tri.0]
                out.append(SIMD3<Double>(Double(p0.x), Double(p0.y), Double(p0.z)))
            }
        }
        return Self.downsamplePoints(out, maxCount: 950)
    }

    private func voxelKey(for p: SIMD3<Float>) -> VoxelKey {
        let inv = 1.0 / paintVoxelSizeMeters
        return VoxelKey(x: Int(floor(p.x * inv)), y: Int(floor(p.y * inv)), z: Int(floor(p.z * inv)))
    }

    private func isPointPainted(_ p: SIMD3<Float>) -> Bool {
        let k = voxelKey(for: p)
        if paintedVoxels.contains(k) { return true }
        // Check immediate 6-neighbors so surface edges along painted boundaries highlight smoothly.
        return paintedVoxels.contains(VoxelKey(x: k.x + 1, y: k.y, z: k.z))
            || paintedVoxels.contains(VoxelKey(x: k.x - 1, y: k.y, z: k.z))
            || paintedVoxels.contains(VoxelKey(x: k.x, y: k.y + 1, z: k.z))
            || paintedVoxels.contains(VoxelKey(x: k.x, y: k.y - 1, z: k.z))
            || paintedVoxels.contains(VoxelKey(x: k.x, y: k.y, z: k.z + 1))
            || paintedVoxels.contains(VoxelKey(x: k.x, y: k.y, z: k.z - 1))
    }

    private static func downsamplePoints(_ pts: [SIMD3<Double>], maxCount: Int) -> [SIMD3<Double>] {
        guard pts.count > maxCount else { return pts }
        let step = max(1, pts.count / maxCount)
        var out: [SIMD3<Double>] = []
        out.reserveCapacity(maxCount)
        for i in stride(from: 0, to: pts.count, by: step) {
            out.append(pts[i])
        }
        return out
    }

    /// Estimates real room shell dimensions (width, depth, height, floorY, centerXZ) from live LiDAR `ARMeshAnchor` triangles.
    public func estimateRoomShellFromMesh() -> (width: Double, depth: Double, height: Double, floorY: Double, centerXZ: SIMD2<Double>)? {
        var wallXs: [Double] = []
        var wallZs: [Double] = []
        var floorYs: [Double] = []
        var allYs: [Double] = []

        for chunk in chunks.values {
            for (tIdx, _) in chunk.triangles.enumerated() {
                let c = chunk.faceCentroids[tIdx]
                let n = chunk.faceNormals[tIdx]
                allYs.append(Double(c.y))
                if abs(n.y) > 0.85 {
                    floorYs.append(Double(c.y))
                } else if abs(n.y) < 0.35 {
                    wallXs.append(Double(c.x))
                    wallZs.append(Double(c.z))
                }
            }
        }

        guard wallXs.count >= 12, wallZs.count >= 12, !allYs.isEmpty else {
            return nil
        }

        wallXs.sort()
        wallZs.sort()
        allYs.sort()
        floorYs.sort()

        func pct(_ arr: [Double], _ p: Double) -> Double {
            guard !arr.isEmpty else { return 0 }
            let idx = min(arr.count - 1, max(0, Int(Double(arr.count - 1) * p)))
            return arr[idx]
        }

        let minX = pct(wallXs, 0.02)
        let maxX = pct(wallXs, 0.98)
        let minZ = pct(wallZs, 0.02)
        let maxZ = pct(wallZs, 0.98)
        let floorY = floorYs.isEmpty ? pct(allYs, 0.05) : pct(floorYs, 0.15)
        let ceilY = pct(allYs, 0.98)

        let width = max(1.2, min(12.0, maxX - minX))
        let depth = max(1.2, min(12.0, maxZ - minZ))
        let height = max(2.0, min(4.2, ceilY - floorY))
        return (
            width: width, depth: depth, height: height, floorY: floorY, centerXZ: SIMD2<Double>((minX + maxX) * 0.5, (minZ + maxZ) * 0.5)
        )
    }

    /// Checks whether a placed furniture OBB at `baseCenter` (floor/surface contact center) collides with
    /// real scanned LiDAR walls or existing objects (ignoring the flat floor slab under the base!).
    public func checkOBBCollisionWithLiveMesh(
        baseCenter: SIMD3<Float>,
        widthMeters: Float,
        heightMeters: Float,
        depthMeters: Float,
        widthStdMeters: Float = 0.01,
        heightStdMeters: Float = 0.01,
        depthStdMeters: Float = 0.01,
        yawRadians: Float,
        pitchRadians: Float = 0,
        rollRadians: Float = 0,
        scaleFactor: Float = 1.0,
        marginMeters: Float = 0.04
    ) -> (status: FitDecisionStatus, collidingPointCount: Int) {
        // Match PrimitiveOverlayGeometryBuilder.appendARPlacementGhost's exact 3-axis rotation & scale!
        let qYaw = simd_quatf(angle: yawRadians, axis: SIMD3<Float>(0, 1, 0))
        let qPitch = simd_quatf(angle: pitchRadians, axis: SIMD3<Float>(1, 0, 0))
        let qRoll = simd_quatf(angle: rollRadians, axis: SIMD3<Float>(0, 0, 1))
        let rot = qYaw * qPitch * qRoll
        let axX = rot.act(SIMD3<Float>(1, 0, 0))
        let axY = rot.act(SIMD3<Float>(0, 1, 0))
        let axZ = rot.act(SIMD3<Float>(0, 0, 1))

        let sc = max(0.25, min(3.0, scaleFactor))
        let hw = max(0.03, widthMeters * 0.5 * sc)
        let hh = max(0.03, heightMeters * sc)
        let hd = max(0.03, depthMeters * 0.5 * sc)
        let marginX = max(marginMeters, 2.0 * max(0.0, widthStdMeters) * sc)
        let marginY = max(marginMeters, 2.0 * max(0.0, heightStdMeters) * sc)
        let marginZ = max(marginMeters, 2.0 * max(0.0, depthStdMeters) * sc)
        let boxCenterWorld = baseCenter + axY * (hh * 0.5)
        let boundRadius = simd_length(SIMD3<Float>(hw + marginX, hh * 0.5 + marginY, hd + marginZ))
        let coverageRadius = boundRadius + 0.65

        let floorStrip = min(0.06, hh * 0.2)
        let usableTop = max(floorStrip + 0.02, hh - 0.02)
        let localCenterY = 0.5 * (floorStrip + usableTop)
        let localHalfY = max(0.01, 0.5 * (usableTop - floorStrip))
        let insetX = max(0.015, 2.0 * max(0.0, widthStdMeters) * sc)
        let insetY = max(0.015, 2.0 * max(0.0, heightStdMeters) * sc)
        let insetZ = max(0.015, 2.0 * max(0.0, depthStdMeters) * sc)
        let innerExt = SIMD3<Float>(
            max(0.005, hw - insetX),
            max(0.005, localHalfY - insetY),
            max(0.005, hd - insetZ)
        )
        let outerExt = SIMD3<Float>(hw + marginX, localHalfY + marginY, hd + marginZ)

        func toBoxLocal(_ p: SIMD3<Float>) -> SIMD3<Float> {
            let rel = p - baseCenter
            return SIMD3<Float>(simd_dot(rel, axX), simd_dot(rel, axY) - localCenterY, simd_dot(rel, axZ))
        }

        var hardHits = 0
        var nearHits = 0
        var coverageTriangles = 0

        // Reject placements whose solid lower bounds penetrate or sit completely underneath the scanned floor
        // (even if floor triangles no longer intersect the underground OBB itself).
        if let detectedFloorY = estimateNearestFloorY(near: boxCenterWorld) {
            let innerHalfYWorld =
                innerExt.x * abs(axX.y) + innerExt.y * abs(axY.y) + innerExt.z * abs(axZ.y)
            let nominalHalfYWorld =
                hw * abs(axX.y) + localHalfY * abs(axY.y) + hd * abs(axZ.y)
            let innerMinYWorld = boxCenterWorld.y - innerHalfYWorld
            let nominalMinYWorld = boxCenterWorld.y - nominalHalfYWorld
            if innerMinYWorld < detectedFloorY - 0.02 {
                return (.fail, 3)
            }
            if nominalMinYWorld < detectedFloorY - 0.015 {
                nearHits += 6
            }
        }

        for chunk in chunks.values {
            let chunkCenter = chunk.boundsCenter
            let distToChunk = simd_distance(chunkCenter, boxCenterWorld)
            if distToChunk > coverageRadius + chunk.boundsRadius {
                continue
            }
            for (tIdx, tri) in chunk.triangles.enumerated() {
                let fc = chunk.faceCentroids[tIdx]
                if simd_distance(fc, boxCenterWorld) <= coverageRadius {
                    coverageTriangles += 1
                }
                if distToChunk > boundRadius + chunk.boundsRadius { continue }
                let v0 = toBoxLocal(chunk.vertices[tri.0])
                let v1 = toBoxLocal(chunk.vertices[tri.1])
                let v2 = toBoxLocal(chunk.vertices[tri.2])

                // Fast conservative AABB rejection against outer envelope before full 13-axis SAT
                let tMin = simd_min(v0, simd_min(v1, v2))
                let tMax = simd_max(v0, simd_max(v1, v2))
                if tMax.x < -outerExt.x || tMin.x > outerExt.x
                    || tMax.y < -outerExt.y || tMin.y > outerExt.y
                    || tMax.z < -outerExt.z || tMin.z > outerExt.z
                {
                    continue
                }

                // Ignore purely flat floor triangles right at the bottom strip
                if abs(simd_dot(chunk.faceNormals[tIdx], axY)) > 0.90 && tMax.y < -localHalfY + 0.02 {
                    continue
                }

                if Self.triangleIntersectsAABB(v0: v0, v1: v1, v2: v2, halfExtents: innerExt) {
                    // Large tessellated wall/plane triangle (>= 0.04 m^2) counts immediately as a solid obstruction!
                    let triArea = 0.5 * simd_length(simd_cross(v1 - v0, v2 - v0))
                    hardHits += (triArea >= 0.04) ? 3 : 1
                    if hardHits >= 3 { return (.fail, hardHits) }
                } else if Self.triangleIntersectsAABB(v0: v0, v1: v1, v2: v2, halfExtents: outerExt) {
                    let triArea = 0.5 * simd_length(simd_cross(v1 - v0, v2 - v0))
                    nearHits += (triArea >= 0.04) ? 6 : 1
                }
            }
        }
        if hardHits >= 3 {
            return (.fail, hardHits)
        }
        if hardHits > 0 {
            // Even 1-2 small solid intersections must NEVER return .pass — treat as marginal!
            return (.marginalNeedsRemeasure, hardHits)
        }
        if coverageTriangles < 6 {
            // No supporting LiDAR mesh around this placement pose yet -> cannot claim it fits!
            return (.blockedByUnknown, 0)
        }
        if nearHits >= 6 {
            return (.marginalNeedsRemeasure, nearHits)
        }
        return (.pass, 0)
    }

    /// Finds the nearest supported vertical LiDAR wall plane around `worldPos` for flush furniture wall snapping
    /// and wall-mounted placement. Clusters coplanar vertical triangles (>= 8 triangles) so small clutter never hijacks wall snap.
    public func findNearestVerticalWall(
        near worldPos: SIMD3<Float>,
        floorY: Float? = nil,
        maxRadius: Float = 2.6
    ) -> (pointOnWall: SIMD3<Float>, inwardNormalXZ: SIMD2<Float>, distance: Float)? {
        let minY = (floorY ?? (worldPos.y - 0.10)) + 0.18
        struct WallClusterKey: Hashable {
            let angleBin: Int
            let distBin: Int
        }
        struct WallAccum {
            var normalSum = SIMD2<Float>.zero
            var posSum = SIMD3<Float>.zero
            var count = 0
            var ptsXZ: [SIMD2<Float>] = []
        }
        var clusters: [WallClusterKey: WallAccum] = [:]
        let posXZ = SIMD2<Float>(worldPos.x, worldPos.z)

        for chunk in chunks.values {
            if hypot(chunk.boundsCenter.x - worldPos.x, chunk.boundsCenter.z - worldPos.z)
                > maxRadius + chunk.boundsRadius
            {
                continue
            }
            for (tIdx, _) in chunk.triangles.enumerated() {
                let n = chunk.faceNormals[tIdx]
                guard abs(n.y) < 0.25 else { continue }
                let fc = chunk.faceCentroids[tIdx]
                guard fc.y >= minY else { continue }
                let fcXZ = SIMD2<Float>(fc.x, fc.z)
                if simd_distance(fcXZ, posXZ) > maxRadius { continue }
                var nXZ = SIMD2<Float>(n.x, n.z)
                let nLen = simd_length(nXZ)
                guard nLen > 1e-4 else { continue }
                nXZ /= nLen
                // Canonicalize sign into [0, pi) for planar clustering
                if nXZ.y < 0 || (abs(nXZ.y) < 1e-4 && nXZ.x < 0) {
                    nXZ = -nXZ
                }
                let ang = atan2(nXZ.y, nXZ.x)
                let aBin = Int(floor(ang / (Float.pi / 18.0)))  // 10° bins
                let dPlane = simd_dot(fcXZ, nXZ)
                let dBin = Int(floor(dPlane / 0.08))  // 8 cm offset bins
                let key = WallClusterKey(angleBin: aBin, distBin: dBin)
                var acc = clusters[key] ?? WallAccum()
                acc.normalSum += nXZ
                acc.posSum += fc
                acc.count += 1
                acc.ptsXZ.append(fcXZ)
                clusters[key] = acc
            }
        }

        var bestResult: (pointOnWall: SIMD3<Float>, inwardNormalXZ: SIMD2<Float>, distance: Float)?
        var bestDist = Float.greatestFiniteMagnitude

        for acc in clusters.values where acc.count >= 8 {
            let avgNLen = simd_length(acc.normalSum)
            guard avgNLen > 1e-4 else { continue }
            var nIn = acc.normalSum / avgNLen
            let centroid = acc.posSum / Float(acc.count)
            let centXZ = SIMD2<Float>(centroid.x, centroid.z)
            // Orient inward normal FROM the wall TOWARD the placed furniture position
            if simd_dot(posXZ - centXZ, nIn) < 0 {
                nIn = -nIn
            }
            let signedDist = simd_dot(posXZ - centXZ, nIn)
            let absDist = abs(signedDist)
            guard absDist <= maxRadius else { continue }

            // Ensure projected point lies within 0.55 m of the actual scanned wall segment lateral span
            let tang = SIMD2<Float>(-nIn.y, nIn.x)
            var minT = Float.greatestFiniteMagnitude
            var maxT = -Float.greatestFiniteMagnitude
            for p in acc.ptsXZ {
                let t = simd_dot(p - centXZ, tang)
                minT = min(minT, t)
                maxT = max(maxT, t)
            }
            let projT = simd_dot(posXZ - centXZ, tang)
            guard projT >= minT - 0.55 && projT <= maxT + 0.55 else { continue }

            let projXZ = posXZ - nIn * signedDist
            let ptOnWall = SIMD3<Float>(projXZ.x, worldPos.y, projXZ.y)
            if absDist < bestDist {
                bestDist = absDist
                bestResult = (ptOnWall, nIn, absDist)
            }
        }
        return bestResult
    }

    /// Finds the highest supported horizontal LiDAR surface (e.g. tabletop, cabinet top, shelf) directly under
    /// a furniture footprint for gravity stacking; falls back cleanly to `floorY` when nothing is underneath.
    public func findSupportSurfaceY(
        under centerXZ: SIMD2<Float>,
        halfW: Float,
        halfD: Float,
        yawRadians: Float,
        floorY: Float
    ) -> (supportY: Float, isElevatedSupport: Bool) {
        let c = cos(yawRadians)
        let s = sin(yawRadians)
        let axX = SIMD2<Float>(c, -s)
        let axZ = SIMD2<Float>(s, c)
        let radius = hypot(halfW, halfD) + 0.15
        var elevatedYs: [Float] = []

        for chunk in chunks.values {
            if hypot(chunk.boundsCenter.x - centerXZ.x, chunk.boundsCenter.z - centerXZ.y)
                > radius + chunk.boundsRadius
            {
                continue
            }
            for (tIdx, _) in chunk.triangles.enumerated() {
                let n = chunk.faceNormals[tIdx]
                guard n.y > 0.85 else { continue }
                let fc = chunk.faceCentroids[tIdx]
                guard fc.y >= floorY + 0.08 && fc.y <= floorY + 2.20 else { continue }
                let rel = SIMD2<Float>(fc.x - centerXZ.x, fc.z - centerXZ.y)
                let lx = abs(simd_dot(rel, axX))
                let lz = abs(simd_dot(rel, axZ))
                if lx <= halfW + 0.04 && lz <= halfD + 0.04 {
                    elevatedYs.append(fc.y)
                }
            }
        }

        guard elevatedYs.count >= 4 else { return (floorY, false) }
        let binSize: Float = 0.05
        var bins: [Int: [Float]] = [:]
        for y in elevatedYs {
            bins[Int(floor(y / binSize)), default: []].append(y)
        }
        // Pick the HIGHEST sufficiently supported horizontal cluster under the footprint
        for key in bins.keys.sorted(by: >) {
            var cluster = bins[key] ?? []
            if let below = bins[key - 1] {
                cluster.append(contentsOf: below)
            }
            if cluster.count >= 4 {
                cluster.sort()
                return (cluster[cluster.count / 2], true)
            }
        }
        return (floorY, false)
    }

    /// Exact Akenine-Möller 13-axis Separating Axis Theorem test for triangle (v0, v1, v2) vs origin-centered AABB.
    private static func triangleIntersectsAABB(
        v0: SIMD3<Float>, v1: SIMD3<Float>, v2: SIMD3<Float>, halfExtents e: SIMD3<Float>
    ) -> Bool {
        // 1. 3 AABB face normals (X, Y, Z)
        let tMin = simd_min(v0, simd_min(v1, v2))
        let tMax = simd_max(v0, simd_max(v1, v2))
        if tMax.x < -e.x || tMin.x > e.x || tMax.y < -e.y || tMin.y > e.y || tMax.z < -e.z || tMin.z > e.z {
            return false
        }
        // 2. Triangle plane normal
        let f0 = v1 - v0
        let f1 = v2 - v1
        let f2 = v0 - v2
        let n = simd_cross(f0, f1)
        let d = simd_dot(n, v0)
        let rPlane = e.x * abs(n.x) + e.y * abs(n.y) + e.z * abs(n.z)
        if abs(d) > rPlane { return false }

        // 3. 9 edge cross-product axes
        let edges = (f0, f1, f2)
        let axes: [SIMD3<Float>] = [
            SIMD3(0, -edges.0.z, edges.0.y), SIMD3(0, -edges.1.z, edges.1.y), SIMD3(0, -edges.2.z, edges.2.y),
            SIMD3(edges.0.z, 0, -edges.0.x), SIMD3(edges.1.z, 0, -edges.1.x), SIMD3(edges.2.z, 0, -edges.2.x),
            SIMD3(-edges.0.y, edges.0.x, 0), SIMD3(-edges.1.y, edges.1.x, 0), SIMD3(-edges.2.y, edges.2.x, 0),
        ]
        for a in axes {
            if simd_length_squared(a) < 1e-10 { continue }
            let p0 = simd_dot(v0, a)
            let p1 = simd_dot(v1, a)
            let p2 = simd_dot(v2, a)
            let r = e.x * abs(a.x) + e.y * abs(a.y) + e.z * abs(a.z)
            if max(p0, max(p1, p2)) < -r || min(p0, min(p1, p2)) > r {
                return false
            }
        }
        return true
    }

    public func upsert(meshAnchors: [ARMeshAnchor]) {
        for anchor in meshAnchors {
            if let chunk = Self.extractChunk(from: anchor) {
                chunks[anchor.identifier] = chunk
            }
        }
        recomputeTotals()
    }

    public func remove(anchorIDs: [UUID]) {
        for id in anchorIDs {
            chunks.removeValue(forKey: id)
        }
        recomputeTotals()
    }

    /// Loads a synthetic multi-shape mesh scene for iOS Simulator verification (door, cylinder, or box).
    public func loadSimulatorDemoMesh(kind: FittedShapeKind) {
        chunks.removeAll()
        let id = UUID()
        let chunk: CachedMeshChunk
        switch kind {
        case .planar:
            // Synthetic 0.90m x 2.05m vertical door panel at z = -1.35m
            chunk = Self.makeDemoDoorMesh(center: SIMD3<Float>(0, 0.05, -1.35), width: 0.90, height: 2.05)
        case .cylinder:
            // Synthetic Ø0.38m x H0.65m vertical cylinder (round stool / column) at z = -1.25m
            chunk = Self.makeDemoCylinderMesh(center: SIMD3<Float>(0, -0.05, -1.25), radius: 0.19, height: 0.65)
        case .box, .freeform, .auto:
            // Synthetic 0.60m x 0.78m x 0.42m cabinet at z = -1.25m
            chunk = Self.makeDemoBoxMesh(center: SIMD3<Float>(0, 0, -1.25), size: SIMD3<Float>(0.60, 0.78, 0.42))
        }
        chunks[id] = chunk
        recomputeTotals()
    }

    /// Dynamically collects points belonging to the selected door/plane or 3D object from all live mesh chunks.
    /// Because this queries the live growing mesh every update, panning across a door or walking around a cylinder
    /// smoothly expands the selected region and fitted shape in real time!
    public func collectSelectedSurfacePoints(
        seedWorldPos: SIMD3<Float>,
        seedNormalWorld: SIMD3<Float>,
        requestedKind: FittedShapeKind,
        maxRadiusMeters: Float,
        supportPlaneYWorld: Float?
    ) -> [SIMD3<Double>] {
        guard !chunks.isEmpty else { return [] }

        let seedN = simd_length(seedNormalWorld) > 1e-4 ? simd_normalize(seedNormalWorld) : SIMD3<Float>(0, 0, 1)
        let isPlanarGrow = (requestedKind == .planar)
        let effectiveRadius = isPlanarGrow ? max(maxRadiusMeters, 2.8) : maxRadiusMeters
        let rSq = effectiveRadius * effectiveRadius

        var out: [SIMD3<Double>] = []
        out.reserveCapacity(600)

        for chunk in chunks.values {
            let chunkDist = simd_distance(chunk.boundsCenter, seedWorldPos)
            if chunkDist > effectiveRadius + chunk.boundsRadius + 0.3 { continue }

            for (tIdx, tri) in chunk.triangles.enumerated() {
                let fc = chunk.faceCentroids[tIdx]
                if simd_distance_squared(fc, seedWorldPos) > rSq { continue }

                if isPlanarGrow {
                    // Coplanar region filter (grows seamlessly across an entire door, wall, or tabletop!).
                    let fn = chunk.faceNormals[tIdx]
                    if abs(simd_dot(fn, seedN)) < 0.86 { continue }
                    let planeDist = abs(simd_dot(fc - seedWorldPos, seedN))
                    if planeDist > 0.055 { continue }
                } else if let floorY = supportPlaneYWorld {
                    // Separate 3D object resting on a horizontal tabletop/floor (exclude flat tabletop triangles).
                    let fn = chunk.faceNormals[tIdx]
                    if fc.y <= floorY + 0.015 && abs(fn.y) > 0.80 {
                        continue
                    }
                }

                // Append triangle centroid + vertices (subsampled when dense)
                let p = chunk.vertices[tri.0]
                out.append(SIMD3<Double>(Double(p.x), Double(p.y), Double(p.z)))
                if out.count < 1400 {
                    let q = chunk.vertices[tri.1]
                    out.append(SIMD3<Double>(Double(q.x), Double(q.y), Double(q.z)))
                }
            }
        }

        // Spatial flood-fill connectivity refinement for 3D objects so nearby separate furniture isn't merged.
        if !isPlanarGrow && out.count > 40 {
            out = Self.keepConnectedCluster(
                points: out, seed: SIMD3<Double>(Double(seedWorldPos.x), Double(seedWorldPos.y), Double(seedWorldPos.z)), voxelMeters: 0.09)
        }

        // Cap point count for <2ms C++20 multi-shape fitting
        if out.count > 900 {
            let strideStep = max(1, out.count / 900)
            var reduced: [SIMD3<Double>] = []
            reduced.reserveCapacity(900)
            for idx in stride(from: 0, to: out.count, by: strideStep) {
                reduced.append(out[idx])
            }
            return reduced
        }
        return out
    }

    /// Builds GPU-ready occluder triangles (for hardware depth prepass) and clean real surface edge lines,
    /// highlighting brush-painted surfaces or corner-selected regions in crisp emerald green.
    public func buildRenderBatch(
        cameraWorldPos: SIMD3<Float>,
        selectedCorners: [SIMD3<Float>],
        useBrushSelection: Bool,
        showSurfaceContours: Bool
    ) -> LiveSurfaceRenderBatch {
        var occluders: [SIMD3<Float>] = []
        var lines: [OverlayColoredVertex] = []
        let maxDrawDist: Float = 4.2
        let maxOccluderTris = 16_000
        let maxLineVerts = 24_000

        occluders.reserveCapacity(min(totalTriangleCount * 3, maxOccluderTris * 3))
        lines.reserveCapacity(min(totalTriangleCount * 2, maxLineVerts))

        let hasCorners = !useBrushSelection && selectedCorners.count >= 2
        let cornerMin =
            hasCorners
            ? selectedCorners.reduce(SIMD3<Float>(repeating: .greatestFiniteMagnitude), simd_min) - SIMD3<Float>(repeating: 0.08)
            : SIMD3<Float>.zero
        let cornerMax =
            hasCorners
            ? selectedCorners.reduce(SIMD3<Float>(repeating: -.greatestFiniteMagnitude), simd_max) + SIMD3<Float>(repeating: 0.08)
            : SIMD3<Float>.zero

        for chunk in chunks.values {
            let camDist = simd_distance(chunk.boundsCenter, cameraWorldPos)
            if camDist > maxDrawDist + chunk.boundsRadius { continue }

            // 1. Hardware depth occluder triangles (real scanned LiDAR geometry)
            if occluders.count < maxOccluderTris * 3 {
                for tri in chunk.triangles {
                    if occluders.count >= maxOccluderTris * 3 { break }
                    occluders.append(chunk.vertices[tri.0])
                    occluders.append(chunk.vertices[tri.1])
                    occluders.append(chunk.vertices[tri.2])
                }
            }

            guard showSurfaceContours, lines.count < maxLineVerts else { continue }

            // 2. Clean real surface contour lines: bright emerald on painted/selected object, subtle on surroundings
            for (idx, edge) in chunk.edges.enumerated() {
                if lines.count >= maxLineVerts { break }
                let p0 = chunk.vertices[edge.0]
                let p1 = chunk.vertices[edge.1]
                let mid = (p0 + p1) * 0.5
                let isCrease = edge.2

                let onSelected: Bool
                if useBrushSelection && !paintedVoxels.isEmpty {
                    onSelected = isPointPainted(mid)
                } else if hasCorners {
                    onSelected =
                        mid.x >= cornerMin.x && mid.x <= cornerMax.x && mid.y >= cornerMin.y && mid.y <= cornerMax.y
                        && mid.z >= cornerMin.z && mid.z <= cornerMax.z
                } else {
                    onSelected = false
                }

                // Keep unpainted flat interior edges sparse and subtle so the camera stays super clean!
                if !isCrease && !onSelected && (idx % 3 != 0) {
                    continue
                }

                let color: SIMD4<Float>
                if onSelected {
                    color =
                        isCrease
                        ? SIMD4<Float>(0.15, 1.0, 0.58, 0.95)  // Vivid emerald for painted/selected contours
                        : SIMD4<Float>(0.20, 0.95, 0.72, 0.45)  // Clear painted fill lines
                } else {
                    color =
                        isCrease
                        ? SIMD4<Float>(0.88, 0.94, 1.0, 0.40)  // Subtle structural creases on unscanned/unselected room
                        : SIMD4<Float>(0.75, 0.86, 1.0, 0.12)  // Very faint coverage hint
                }
                lines.append(OverlayColoredVertex(position: p0, color: color))
                lines.append(OverlayColoredVertex(position: p1, color: color))
            }
        }

        // Draw crisp 3D corner pins / connecting guides when user marks 2 or 3 corners
        if !selectedCorners.isEmpty {
            let pinCol = SIMD4<Float>(1.0, 0.90, 0.15, 1.0)
            let r: Float = 0.025
            for c in selectedCorners {
                lines.append(OverlayColoredVertex(position: c - SIMD3(r, 0, 0), color: pinCol))
                lines.append(OverlayColoredVertex(position: c + SIMD3(r, 0, 0), color: pinCol))
                lines.append(OverlayColoredVertex(position: c - SIMD3(0, r, 0), color: pinCol))
                lines.append(OverlayColoredVertex(position: c + SIMD3(0, r, 0), color: pinCol))
                lines.append(OverlayColoredVertex(position: c - SIMD3(0, 0, r), color: pinCol))
                lines.append(OverlayColoredVertex(position: c + SIMD3(0, 0, r), color: pinCol))
            }
            for idx in 0..<(selectedCorners.count - 1) {
                lines.append(OverlayColoredVertex(position: selectedCorners[idx], color: pinCol))
                lines.append(OverlayColoredVertex(position: selectedCorners[idx + 1], color: pinCol))
            }
        }

        return LiveSurfaceRenderBatch(
            occluderTriangles: occluders,
            surfaceEdgeLines: lines,
            scannedTriangleCount: totalTriangleCount,
            selectedPointCount: paintedVoxels.count
        )
    }

    // MARK: - Private Geometry Helpers

    private func recomputeTotals() {
        totalTriangleCount = chunks.values.reduce(0) { $0 + $1.triangles.count }
    }

    private struct EdgeKey: Hashable {
        let a: Int
        let b: Int
        init(_ i: Int, _ j: Int) {
            if i < j {
                a = i
                b = j
            } else {
                a = j
                b = i
            }
        }
    }

    private struct VoxelKey: Hashable {
        let x: Int
        let y: Int
        let z: Int
    }

    /// 3D voxel flood-fill from the user's reticle seed so adjacent unconnected furniture is excluded.
    private static func keepConnectedCluster(points: [SIMD3<Double>], seed: SIMD3<Double>, voxelMeters: Double) -> [SIMD3<Double>] {
        let inv = 1.0 / max(0.02, voxelMeters)
        func keyFor(_ p: SIMD3<Double>) -> VoxelKey {
            VoxelKey(x: Int(floor(p.x * inv)), y: Int(floor(p.y * inv)), z: Int(floor(p.z * inv)))
        }

        var buckets: [VoxelKey: [SIMD3<Double>]] = [:]
        buckets.reserveCapacity(points.count / 2)
        for p in points {
            buckets[keyFor(p), default: []].append(p)
        }

        // Start from the occupied voxel closest to the reticle seed.
        let seedKey = keyFor(seed)
        let startKey: VoxelKey
        if buckets[seedKey] != nil {
            startKey = seedKey
        } else if let nearest = buckets.keys.min(by: { a, b in
            let da = (a.x - seedKey.x) * (a.x - seedKey.x) + (a.y - seedKey.y) * (a.y - seedKey.y) + (a.z - seedKey.z) * (a.z - seedKey.z)
            let db = (b.x - seedKey.x) * (b.x - seedKey.x) + (b.y - seedKey.y) * (b.y - seedKey.y) + (b.z - seedKey.z) * (b.z - seedKey.z)
            return da < db
        }) {
            startKey = nearest
        } else {
            return points
        }

        var visited: Set<VoxelKey> = [startKey]
        var queue: [VoxelKey] = [startKey]
        var head = 0
        while head < queue.count {
            let cur = queue[head]
            head += 1
            for dx in -1...1 {
                for dy in -1...1 {
                    for dz in -1...1 where !(dx == 0 && dy == 0 && dz == 0) {
                        let nb = VoxelKey(x: cur.x + dx, y: cur.y + dy, z: cur.z + dz)
                        if buckets[nb] != nil && !visited.contains(nb) {
                            visited.insert(nb)
                            queue.append(nb)
                        }
                    }
                }
            }
        }

        var connected: [SIMD3<Double>] = []
        connected.reserveCapacity(points.count)
        for k in visited {
            if let pts = buckets[k] {
                connected.append(contentsOf: pts)
            }
        }
        return connected.count >= 16 ? connected : points
    }

    private static func extractChunk(from anchor: ARMeshAnchor) -> CachedMeshChunk? {
        let geom = anchor.geometry
        let vCount = geom.vertices.count
        let fCount = geom.faces.count
        guard vCount >= 3, fCount >= 1 else { return nil }

        let modelToWorld = anchor.transform
        let vBase = geom.vertices.buffer.contents().advanced(by: geom.vertices.offset)
        let vStride = geom.vertices.stride

        var worldVerts: [SIMD3<Float>] = []
        worldVerts.reserveCapacity(vCount)
        var minP = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var maxP = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)

        for i in 0..<vCount {
            let ptr = vBase.advanced(by: i * vStride).assumingMemoryBound(to: Float.self)
            let local = SIMD4<Float>(ptr[0], ptr[1], ptr[2], 1.0)
            let w = modelToWorld * local
            let p = SIMD3<Float>(w.x, w.y, w.z)
            worldVerts.append(p)
            minP = simd_min(minP, p)
            maxP = simd_max(maxP, p)
        }

        let iBase = geom.faces.buffer.contents()
        let bytesPerIdx = geom.faces.bytesPerIndex
        let idxPerFace = geom.faces.indexCountPerPrimitive
        guard idxPerFace == 3 else { return nil }

        var triangles: [(Int, Int, Int)] = []
        var faceNormals: [SIMD3<Float>] = []
        var faceCentroids: [SIMD3<Float>] = []
        triangles.reserveCapacity(fCount)
        faceNormals.reserveCapacity(fCount)
        faceCentroids.reserveCapacity(fCount)

        var edgeToFaces: [EdgeKey: (Int, Int?)] = [:]
        edgeToFaces.reserveCapacity(fCount * 2)

        for f in 0..<fCount {
            let base = f * 3
            let i0: Int
            let i1: Int
            let i2: Int
            if bytesPerIdx == 4 {
                let p = iBase.assumingMemoryBound(to: UInt32.self)
                i0 = Int(p[base])
                i1 = Int(p[base + 1])
                i2 = Int(p[base + 2])
            } else if bytesPerIdx == 2 {
                let p = iBase.assumingMemoryBound(to: UInt16.self)
                i0 = Int(p[base])
                i1 = Int(p[base + 1])
                i2 = Int(p[base + 2])
            } else {
                continue
            }
            guard i0 < vCount, i1 < vCount, i2 < vCount else { continue }
            let p0 = worldVerts[i0], p1 = worldVerts[i1], p2 = worldVerts[i2]
            let rawN = simd_cross(p1 - p0, p2 - p0)
            let nLen = simd_length(rawN)
            guard nLen > 1e-6 else { continue }
            let n = rawN / nLen
            let tIndex = triangles.count
            triangles.append((i0, i1, i2))
            faceNormals.append(n)
            faceCentroids.append((p0 + p1 + p2) * (1.0 / 3.0))

            for ek in [EdgeKey(i0, i1), EdgeKey(i1, i2), EdgeKey(i2, i0)] {
                if let existing = edgeToFaces[ek] {
                    if existing.1 == nil {
                        edgeToFaces[ek] = (existing.0, tIndex)
                    }
                } else {
                    edgeToFaces[ek] = (tIndex, nil)
                }
            }
        }

        // Classify crease (>22 deg dihedral) & boundary edges for crisp, clutter-free real-surface wireframe.
        let creaseCos: Float = cos(22.0 * Float.pi / 180.0)
        var edges: [(Int, Int, Bool)] = []
        edges.reserveCapacity(edgeToFaces.count)
        for (ek, pair) in edgeToFaces {
            let isCrease: Bool
            if let f1 = pair.1 {
                isCrease = simd_dot(faceNormals[pair.0], faceNormals[f1]) < creaseCos
            } else {
                isCrease = true  // boundary edge of scanned area!
            }
            edges.append((ek.a, ek.b, isCrease))
        }

        let center = (minP + maxP) * 0.5
        let radius = simd_length(maxP - center)
        return CachedMeshChunk(
            vertices: worldVerts,
            triangles: triangles,
            faceNormals: faceNormals,
            faceCentroids: faceCentroids,
            edges: edges,
            boundsCenter: center,
            boundsRadius: radius
        )
    }

    // MARK: - Synthetic Simulator Demo Meshes

    private static func makeDemoDoorMesh(center: SIMD3<Float>, width: Float, height: Float) -> CachedMeshChunk {
        let cols = 6, rows = 10
        var verts: [SIMD3<Float>] = []
        for r in 0...rows {
            for c in 0...cols {
                let fx = (Float(c) / Float(cols) - 0.5) * width
                let fy = (Float(r) / Float(rows) - 0.5) * height
                verts.append(center + SIMD3<Float>(fx, fy, 0))
            }
        }
        var tris: [(Int, Int, Int)] = []
        for r in 0..<rows {
            for c in 0..<cols {
                let i0 = r * (cols + 1) + c
                let i1 = i0 + 1
                let i2 = i0 + (cols + 1)
                let i3 = i2 + 1
                tris.append((i0, i1, i3))
                tris.append((i0, i3, i2))
            }
        }
        return buildChunkFromVertsAndTris(verts: verts, triangles: tris)
    }

    private static func makeDemoCylinderMesh(center: SIMD3<Float>, radius: Float, height: Float) -> CachedMeshChunk {
        let segs = 24, rings = 5
        var verts: [SIMD3<Float>] = []
        for r in 0...rings {
            let fy = (Float(r) / Float(rings) - 0.5) * height
            for s in 0..<segs {
                let a = (Float(s) / Float(segs)) * 2.0 * Float.pi
                verts.append(center + SIMD3<Float>(cos(a) * radius, fy, sin(a) * radius))
            }
        }
        let topCenterIdx = verts.count
        verts.append(center + SIMD3<Float>(0, height * 0.5, 0))

        var tris: [(Int, Int, Int)] = []
        for r in 0..<rings {
            for s in 0..<segs {
                let nextS = (s + 1) % segs
                let i0 = r * segs + s
                let i1 = r * segs + nextS
                let i2 = (r + 1) * segs + s
                let i3 = (r + 1) * segs + nextS
                tris.append((i0, i1, i3))
                tris.append((i0, i3, i2))
            }
        }
        // Top cap
        let topRingBase = rings * segs
        for s in 0..<segs {
            let nextS = (s + 1) % segs
            tris.append((topCenterIdx, topRingBase + s, topRingBase + nextS))
        }
        return buildChunkFromVertsAndTris(verts: verts, triangles: tris)
    }

    private static func makeDemoBoxMesh(center: SIMD3<Float>, size: SIMD3<Float>) -> CachedMeshChunk {
        let hx = size.x * 0.5, hy = size.y * 0.5, hz = size.z * 0.5
        let verts: [SIMD3<Float>] = [
            SIMD3(-hx, -hy, -hz), SIMD3(hx, -hy, -hz), SIMD3(hx, hy, -hz), SIMD3(-hx, hy, -hz),
            SIMD3(-hx, -hy, hz), SIMD3(hx, -hy, hz), SIMD3(hx, hy, hz), SIMD3(-hx, hy, hz),
        ].map { center + $0 }
        let tris: [(Int, Int, Int)] = [
            (4, 5, 6), (4, 6, 7),  // Front
            (1, 0, 3), (1, 3, 2),  // Back
            (5, 1, 2), (5, 2, 6),  // Right
            (0, 4, 7), (0, 7, 3),  // Left
            (7, 6, 2), (7, 2, 3),  // Top
            (0, 1, 5), (0, 5, 4),  // Bottom
        ]
        return buildChunkFromVertsAndTris(verts: verts, triangles: tris)
    }

    private static func buildChunkFromVertsAndTris(verts: [SIMD3<Float>], triangles: [(Int, Int, Int)]) -> CachedMeshChunk {
        var normals: [SIMD3<Float>] = []
        var centroids: [SIMD3<Float>] = []
        var edgeToFaces: [EdgeKey: (Int, Int?)] = [:]
        var minP = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var maxP = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for v in verts {
            minP = simd_min(minP, v)
            maxP = simd_max(maxP, v)
        }
        for (idx, t) in triangles.enumerated() {
            let p0 = verts[t.0], p1 = verts[t.1], p2 = verts[t.2]
            normals.append(simd_normalize(simd_cross(p1 - p0, p2 - p0)))
            centroids.append((p0 + p1 + p2) * (1.0 / 3.0))
            for ek in [EdgeKey(t.0, t.1), EdgeKey(t.1, t.2), EdgeKey(t.2, t.0)] {
                if let ex = edgeToFaces[ek] {
                    if ex.1 == nil { edgeToFaces[ek] = (ex.0, idx) }
                } else {
                    edgeToFaces[ek] = (idx, nil)
                }
            }
        }
        let creaseCos: Float = cos(22.0 * Float.pi / 180.0)
        let edges: [(Int, Int, Bool)] = edgeToFaces.map { ek, pair in
            if let f1 = pair.1 {
                return (ek.a, ek.b, simd_dot(normals[pair.0], normals[f1]) < creaseCos)
            }
            return (ek.a, ek.b, true)
        }
        let center = (minP + maxP) * 0.5
        return CachedMeshChunk(
            vertices: verts,
            triangles: triangles,
            faceNormals: normals,
            faceCentroids: centroids,
            edges: edges,
            boundsCenter: center,
            boundsRadius: simd_length(maxP - center)
        )
    }
}
