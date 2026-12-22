import Foundation
import simd

/// Physical gravity & architectural contact mode for placing furniture.
/// Furniture can NEVER float unsupported in open air: it must rest on the floor, rest on a supporting
/// surface (stacking), or anchor flush against a vertical wall (wall-mounted).
public enum PlacementContactMode: String, Codable, CaseIterable, Sendable {
    case floorGravity
    case floorAndWallFlush
    case stackOnSupport
    case wallMounted

    public var displayName: String {
        switch self {
        case .floorGravity: return "贴地重力"
        case .floorAndWallFlush: return "贴地贴墙"
        case .stackOnSupport: return "叠放支撑"
        case .wallMounted: return "墙面挂装"
        }
    }
}

/// Which vertical side of a furniture piece touches a wall when snapping flush.
public enum PlacementWallFace: String, Codable, CaseIterable, Sendable {
    case backNegZ
    case rightPosX
    case frontPosZ
    case leftNegX

    public var displayName: String {
        switch self {
        case .backNegZ: return "背面贴墙"
        case .rightPosX: return "右侧贴墙"
        case .frontPosZ: return "正面贴墙"
        case .leftNegX: return "左侧贴墙"
        }
    }

    public var shortLabel: String {
        switch self {
        case .backNegZ: return "背面"
        case .rightPosX: return "右侧"
        case .frontPosZ: return "正面"
        case .leftNegX: return "左侧"
        }
    }

    public var nextClockwise: PlacementWallFace {
        switch self {
        case .backNegZ: return .rightPosX
        case .rightPosX: return .frontPosZ
        case .frontPosZ: return .leftNegX
        case .leftNegX: return .backNegZ
        }
    }

    /// Computes the 4-DoF yaw angle (radians around +Y) that makes this face sit flush against a wall
    /// whose unit inward normal (pointing from the wall into the room) is `wallInwardNormalXZ`.
    public func alignedYaw(forWallInwardNormal nIn: SIMD2<Double>) -> Double {
        let len = simd_length(nIn)
        guard len > 1e-6 else { return 0.0 }
        let n = nIn / len
        // Convention: local +X = (cos(yaw), -sin(yaw)), local +Z = (sin(yaw), cos(yaw))
        switch self {
        case .backNegZ:
            // Local -Z touches wall -> local +Z points along +n
            return atan2(n.x, n.y)
        case .frontPosZ:
            // Local +Z touches wall -> local +Z points along -n
            return atan2(-n.x, -n.y)
        case .leftNegX:
            // Local -X touches wall -> local +X points along +n
            return atan2(-n.y, n.x)
        case .rightPosX:
            // Local +X touches wall -> local +X points along -n
            return atan2(n.y, -n.x)
        }
    }

    /// Half-thickness from object center to this face along the wall normal.
    public func flushHalfExtent(widthMeters: Double, depthMeters: Double) -> Double {
        switch self {
        case .backNegZ, .frontPosZ: return max(0.01, depthMeters * 0.5)
        case .leftNegX, .rightPosX: return max(0.01, widthMeters * 0.5)
        }
    }
}

/// Which face of a furniture item rests on the floor / horizontal support under gravity.
public enum PlacementFloorFace: String, Codable, CaseIterable, Sendable {
    case bottomNegY
    case backNegZ
    case leftNegX
    case rightPosX
    case frontPosZ
    case topPosY

    public var displayName: String {
        switch self {
        case .bottomNegY: return "底面贴地"
        case .backNegZ: return "背面贴地"
        case .leftNegX: return "左侧贴地"
        case .rightPosX: return "右侧贴地"
        case .frontPosZ: return "正面贴地"
        case .topPosY: return "顶面贴地"
        }
    }

    public var nextFace: PlacementFloorFace {
        let all = Self.allCases
        let idx = all.firstIndex(of: self) ?? 0
        return all[(idx + 1) % all.count]
    }

    /// Pitch (around local X) and Roll (around local Z) needed to place this face flat on the floor.
    public var eulerPitchRoll: (pitch: Float, roll: Float) {
        switch self {
        case .bottomNegY: return (0, 0)
        case .backNegZ: return (-.pi * 0.5, 0)
        case .frontPosZ: return (.pi * 0.5, 0)
        case .leftNegX: return (0, -.pi * 0.5)
        case .rightPosX: return (0, .pi * 0.5)
        case .topPosY: return (0, .pi)
        }
    }

    /// Effective upright (width, height, depth) after resting this face on a horizontal support.
    public func effectiveDimensions(width: Double, height: Double, depth: Double) -> (width: Double, height: Double, depth: Double) {
        switch self {
        case .bottomNegY, .topPosY:
            return (width, height, depth)
        case .backNegZ, .frontPosZ:
            return (width, depth, height)
        case .leftNegX, .rightPosX:
            return (height, width, depth)
        }
    }
}

public struct WallSnapResult: Sendable, Equatable {
    public var xMeters: Double
    public var zMeters: Double
    public var yawRadians: Double
    public var wallIndex: Int
    public var wallDistanceMeters: Double
    public var wallInwardNormalXZ: SIMD2<Double>
}

public struct GravityElevationResult: Sendable, Equatable {
    public var yMeters: Double
    public var supportName: String
    public var isStackedOnFurniture: Bool
}

/// Gravity-aware placement, wall-face flush snapping, vertical stacking, and concave polygon triangulation engine.
public enum PlacementGravityEngine {
    /// Snaps `instance` so its selected `wallFace` sits strictly flush against the nearest perimeter wall of `room`.
    public static func snapToNearestRoomWall(
        instance: RoomObjectInstance,
        room: RoomShellRecord,
        wallFace: PlacementWallFace,
        gapMeters: Double = 0.005
    ) -> WallSnapResult? {
        let poly = room.effectivePolygonXZ()
        guard poly.count >= 3 else { return nil }
        let pos = SIMD2<Double>(instance.xMeters, instance.zMeters)
        let n = poly.count

        var bestIdx = -1
        var bestDist = Double.greatestFiniteMagnitude
        var bestProj = pos
        var bestInward = SIMD2<Double>(0, 1)
        var bestSegStart = SIMD2<Double>(0, 0)
        var bestSegEnd = SIMD2<Double>(1, 0)

        for i in 0..<n {
            let a = poly[i]
            let b = poly[(i + 1) % n]
            let ab = b - a
            let len = simd_length(ab)
            guard len > 0.08 else { continue }
            let dir = ab / len
            let t = max(0.0, min(len, simd_dot(pos - a, dir)))
            let proj = a + dir * t
            let dist = simd_distance(pos, proj)

            if dist < bestDist {
                // Determine exact inward normal pointing into the room interior (works for CW or CCW, convex or concave!)
                let n1 = SIMD2<Double>(-dir.y, dir.x)
                let n2 = -n1
                let mid = (a + b) * 0.5
                let eps = min(0.05, len * 0.25)
                let inward: SIMD2<Double>
                if pointInPolygon(mid + n1 * eps, polygon: poly) {
                    inward = n1
                } else if pointInPolygon(mid + n2 * eps, polygon: poly) {
                    inward = n2
                } else {
                    // Fallback: point toward current object position
                    inward = simd_dot(pos - proj, n1) >= 0 ? n1 : n2
                }
                bestDist = dist
                bestIdx = i
                bestProj = proj
                bestInward = inward
                bestSegStart = a
                bestSegEnd = b
            }
        }

        guard bestIdx >= 0 else { return nil }
        let segVec = bestSegEnd - bestSegStart
        let segLen = simd_length(segVec)
        let segDir = segVec / max(1e-6, segLen)
        let flushHalf = wallFace.flushHalfExtent(widthMeters: instance.widthMeters, depthMeters: instance.depthMeters)
        let alongHalf: Double =
            (wallFace == .backNegZ || wallFace == .frontPosZ)
            ? instance.widthMeters * 0.5
            : instance.depthMeters * 0.5

        // Clamp along-wall position inside the wall span when the wall is wider than the furniture
        var tProj = simd_dot(bestProj - bestSegStart, segDir)
        let minT = alongHalf + gapMeters
        let maxT = segLen - alongHalf - gapMeters
        if minT <= maxT {
            tProj = max(minT, min(maxT, tProj))
        } else {
            tProj = segLen * 0.5
        }
        let clampedOnWall = bestSegStart + segDir * tProj
        let snapped = clampedOnWall + bestInward * (flushHalf + gapMeters)
        let yaw = wallFace.alignedYaw(forWallInwardNormal: bestInward)

        return WallSnapResult(
            xMeters: snapped.x,
            zMeters: snapped.y,
            yawRadians: yaw,
            wallIndex: bestIdx,
            wallDistanceMeters: bestDist,
            wallInwardNormalXZ: bestInward
        )
    }

    /// Resolves physically valid gravity elevation for `item` among `otherInstances` in a room:
    /// - `.floorGravity` / `.floorAndWallFlush`: locked to `floorY` (no floating!)
    /// - `.stackOnSupport`: lands on the highest furniture top directly supporting `item`'s footprint, or `floorY`
    /// - `.wallMounted`: clamps requested height safely between `floorY` and `ceilingY - item.heightMeters`
    public static func resolveGravityElevation(
        for item: RoomObjectInstance,
        among allInstances: [RoomObjectInstance],
        floorY: Double = 0.0,
        ceilingY: Double,
        mode: PlacementContactMode,
        requestedElevationY: Double? = nil
    ) -> GravityElevationResult {
        switch mode {
        case .floorGravity, .floorAndWallFlush:
            return GravityElevationResult(yMeters: floorY, supportName: "地面", isStackedOnFurniture: false)

        case .wallMounted:
            let maxY = max(floorY, ceilingY - item.heightMeters)
            let targetY = max(floorY, min(maxY, requestedElevationY ?? item.yMeters))
            return GravityElevationResult(yMeters: targetY, supportName: "墙面挂装", isStackedOnFurniture: false)

        case .stackOnSupport:
            var bestY = floorY
            var bestName = "地面"
            var stacked = false
            let maxAllowedY = max(floorY, ceilingY - item.heightMeters)

            for other in allInstances where other.id != item.id && other.roomId == item.roomId {
                // Only stack onto rigid/stable horizontal furniture surfaces (not soft curtains!)
                guard other.rigidity != .soft else { continue }
                let candidateTop = other.yMeters + other.heightMeters
                guard candidateTop > bestY + 1e-4, candidateTop <= maxAllowedY + 1e-4 else { continue }
                if footprintsOverlapForSupport(upper: item, lower: other) {
                    bestY = candidateTop
                    bestName = other.name
                    stacked = true
                }
            }
            return GravityElevationResult(yMeters: bestY, supportName: bestName, isStackedOnFurniture: stacked)
        }
    }

    /// Ear-clipping triangulation of any simple 2D polygon (convex OR concave L/U/H corridors) returning
    /// CCW triangle index triples into `polygon` suitable for 3D floor rendering.
    public static func triangulateSimplePolygonXZ(_ polygon: [SIMD2<Double>]) -> [(Int, Int, Int)] {
        let n = polygon.count
        guard n >= 3 else { return [] }
        if n == 3 { return [(0, 1, 2)] }

        // Compute signed area in XZ; normalize working index order so polygon is CCW in (x, z)
        var signedArea2 = 0.0
        for i in 0..<n {
            let a = polygon[i]
            let b = polygon[(i + 1) % n]
            signedArea2 += (a.x * b.y - b.x * a.y)
        }
        var indices = Array(0..<n)
        if signedArea2 < 0 {
            indices.reverse()
        }

        func cross2(_ a: SIMD2<Double>, _ b: SIMD2<Double>, _ c: SIMD2<Double>) -> Double {
            (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
        }
        func pointInTri(_ p: SIMD2<Double>, _ a: SIMD2<Double>, _ b: SIMD2<Double>, _ c: SIMD2<Double>) -> Bool {
            let c1 = cross2(a, b, p)
            let c2 = cross2(b, c, p)
            let c3 = cross2(c, a, p)
            return c1 >= -1e-9 && c2 >= -1e-9 && c3 >= -1e-9
        }

        var tris: [(Int, Int, Int)] = []
        tris.reserveCapacity(n - 2)
        var guardCounter = 0
        while indices.count > 3 && guardCounter < n * n {
            guardCounter += 1
            var earFound = false
            let m = indices.count
            for i in 0..<m {
                let iPrev = indices[(i + m - 1) % m]
                let iCurr = indices[i]
                let iNext = indices[(i + 1) % m]
                let a = polygon[iPrev]
                let b = polygon[iCurr]
                let c = polygon[iNext]
                // Must be a strictly convex ear
                guard cross2(a, b, c) > 1e-9 else { continue }
                var containsOther = false
                for j in 0..<m {
                    let idx = indices[j]
                    if idx == iPrev || idx == iCurr || idx == iNext { continue }
                    if pointInTri(polygon[idx], a, b, c) {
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
            if !earFound {
                // Degenerate/collinear fallback: clip minimal triangle to finish cleanly
                tris.append((indices[0], indices[1], indices[2]))
                indices.remove(at: 1)
            }
        }
        if indices.count == 3 {
            tris.append((indices[0], indices[1], indices[2]))
        }
        return tris
    }

    // MARK: - Private Geometry Helpers

    private static func footprintsOverlapForSupport(upper: RoomObjectInstance, lower: RoomObjectInstance) -> Bool {
        // Require the upper object's center (or significant footprint area) to lie inside the lower object's OBB
        // so gravity stacking never balances precariously on a 1 cm edge!
        let c = cos(lower.yawRadians)
        let s = sin(lower.yawRadians)
        let axX = SIMD2<Double>(c, -s)
        let axZ = SIMD2<Double>(s, c)
        let rel = SIMD2<Double>(upper.xMeters - lower.xMeters, upper.zMeters - lower.zMeters)
        let lx = abs(simd_dot(rel, axX))
        let lz = abs(simd_dot(rel, axZ))
        // Center of upper furniture must project inside lower support's footprint (with slight 3 cm tolerance)
        return lx <= lower.widthMeters * 0.5 + 0.03 && lz <= lower.depthMeters * 0.5 + 0.03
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
}
