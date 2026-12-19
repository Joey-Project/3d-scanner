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

/// Manages real-time ARKit LiDAR Scene Reconstruction meshes (`ARMeshAnchor`) and Simulator demo meshes.
/// Supports three intuitive scoping methods without fixed-radius single-point cutoffs:
/// 1. Brush Paint (default): hold to spray-paint any real surface (full 2m door, 3 sides of a shoe cabinet, or a cylinder).
/// 2. Quick 2-Corner Box: tap 2 opposite corners with the reticle; extracts only surface triangles inside those bounds.
/// 3. Precision 3-Corner Prism: tap 2 base/front corners + 1 height/depth corner.
@MainActor
public final class LiveSurfaceMeshManager {
    private var chunks: [UUID: CachedMeshChunk] = [:]
    private var totalTriangleCount: Int = 0

    // Persistent brush selection stored as 6cm spatial voxels + stroke history for instant Undo.
    private var paintedVoxels: Set<VoxelKey> = []
    private var strokeHistory: [[VoxelKey]] = []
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
    public var canUndoPaintStroke: Bool { !strokeHistory.isEmpty }
    public var scannedTriangleCount: Int { totalTriangleCount }

    public func beginNewPaintStroke() {
        strokeHistory.append([])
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

        if strokeHistory.isEmpty && !isErase {
            strokeHistory.append([])
        }

        // Paint directly from live mesh triangles near the reticle brush.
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
                        touchedCount += 1
                    }
                } else {
                    if paintedVoxels.insert(vk).inserted {
                        strokeHistory[strokeHistory.count - 1].append(vk)
                        touchedCount += 1
                    }
                }
            }
        }

        // Always mark the reticle hit voxel itself so painting works smoothly even before mesh finalizes a corner.
        let centerKey = voxelKey(for: worldPos)
        if isErase {
            paintedVoxels.remove(centerKey)
        } else if paintedVoxels.insert(centerKey).inserted {
            strokeHistory[strokeHistory.count - 1].append(centerKey)
            touchedCount += 1
        }
        return touchedCount
    }

    public func undoLastPaintStroke() {
        guard let last = strokeHistory.popLast() else { return }
        for k in last {
            paintedVoxels.remove(k)
        }
    }

    /// Pre-paints the entire synthetic demo mesh in Simulator so the full closed loop can be tested immediately.
    public func paintAllDemoChunks() {
        clearPaintSelection()
        beginNewPaintStroke()
        for chunk in chunks.values {
            for fc in chunk.faceCentroids {
                let vk = voxelKey(for: fc)
                if paintedVoxels.insert(vk).inserted {
                    strokeHistory[strokeHistory.count - 1].append(vk)
                }
            }
        }
    }

    /// Collects all real mesh surface points currently painted by the user's brush (unlimited span — handles full 2m doors & cabinets!).
    public func collectBrushPaintedPoints() -> [SIMD3<Double>] {
        guard !paintedVoxels.isEmpty, !chunks.isEmpty else { return [] }
        var out: [SIMD3<Double>] = []
        out.reserveCapacity(900)

        for chunk in chunks.values {
            for (tIdx, tri) in chunk.triangles.enumerated() {
                let fc = chunk.faceCentroids[tIdx]
                guard isPointPainted(fc) else { continue }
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

        if corners.count >= 3 {
            // Precision 3-point mode: corner 2 explicitly specifies depth or height extent!
            let d2 = corners[2] - origin
            let u2 = simd_dot(d2, axisU)
            let w2 = simd_dot(d2, axisW)
            uMin = min(uMin, u2)
            uMax = max(uMax, u2)
            yMin = min(yMin, corners[2].y)
            yMax = max(yMax, corners[2].y)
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
                // Exclude flat floor right at the bottom edge when scoping a standing 3D cabinet.
                if requestedKind != .planar && fc.y < yMin + 0.015 && abs(chunk.faceNormals[tIdx].y) > 0.85 {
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
        centerWorld: SIMD3<Float>
    ) -> [(SIMD3<Float>, SIMD3<Float>)] {
        var segs: [(SIMD3<Float>, SIMD3<Float>)] = []
        segs.reserveCapacity(600)
        for chunk in chunks.values {
            for edge in chunk.edges where edge.2 {
                if segs.count >= 800 { break }
                let p0 = chunk.vertices[edge.0]
                let p1 = chunk.vertices[edge.1]
                let mid = (p0 + p1) * 0.5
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
        yawRadians: Float,
        marginMeters: Float = 0.04
    ) -> (status: FitDecisionStatus, collidingPointCount: Int) {
        let c = cos(yawRadians)
        let s = sin(yawRadians)
        let axX = SIMD3<Float>(c, 0, -s)
        let axZ = SIMD3<Float>(s, 0, c)
        let hw = max(0.03, widthMeters * 0.5)
        let hd = max(0.03, depthMeters * 0.5)
        let boundRadius = hypot(hw + marginMeters, hd + marginMeters) + heightMeters

        var hardHits = 0
        var nearHits = 0

        for chunk in chunks.values {
            let chunkCenter = chunk.boundsCenter
            if simd_distance(chunkCenter, baseCenter + SIMD3<Float>(0, heightMeters * 0.5, 0)) > boundRadius + chunk.boundsRadius {
                continue
            }
            for (tIdx, _) in chunk.triangles.enumerated() {
                let fc = chunk.faceCentroids[tIdx]
                let dy = fc.y - baseCenter.y
                if dy < 0.06 || dy > heightMeters - 0.02 { continue }
                let rel = fc - baseCenter
                let lx = abs(simd_dot(rel, axX))
                let lz = abs(simd_dot(rel, axZ))
                if lx < hw - 0.015 && lz < hd - 0.015 {
                    hardHits += 1
                    if hardHits >= 8 { return (.fail, hardHits) }
                } else if lx < hw + marginMeters && lz < hd + marginMeters {
                    nearHits += 1
                }
            }
        }
        if hardHits >= 3 {
            return (.fail, hardHits)
        }
        if nearHits >= 6 {
            return (.marginalNeedsRemeasure, nearHits)
        }
        return (.pass, 0)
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
