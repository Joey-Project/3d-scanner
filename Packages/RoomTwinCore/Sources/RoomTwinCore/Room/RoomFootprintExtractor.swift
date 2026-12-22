import Foundation
import simd

public struct ExtractedRoomFootprint: Sendable, Equatable {
    public var polygonRoomXZ: [RoomPoint2D]
    public var widthMeters: Double
    public var depthMeters: Double
    public var heightMeters: Double
    public var floorYWorld: Double
    public var centerXZWorld: SIMD2<Double>
    public var style: RoomFootprintStyle
}

/// Extracts non-rectangular 2D room/corridor footprints (L-shaped, U-shaped / 凹字形, curved rooms)
/// from 3D floor + wall sample points using a 2D occupancy grid, morphological closing, outer contour tracing,
/// Douglas-Peucker simplification (`.rawPolygon`), and optional Manhattan 90° wall snapping (`.orthogonalPolygon`).
public enum RoomFootprintExtractor {
    public static func extract(
        floorPointsWorld: [SIMD3<Double>],
        wallPointsWorld: [SIMD3<Double>],
        wallNormalsWorld: [SIMD3<Double>] = [],
        allYsWorld: [Double],
        style: RoomFootprintStyle,
        cellSizeMeters: Double = 0.14
    ) -> ExtractedRoomFootprint? {
        let footprintSamples = floorPointsWorld.count >= 20 ? floorPointsWorld : (floorPointsWorld + wallPointsWorld)
        guard footprintSamples.count >= 16 else { return nil }

        let ys = (allYsWorld.isEmpty ? footprintSamples.map(\.y) : allYsWorld).sorted()
        func pct(_ arr: [Double], _ p: Double) -> Double {
            guard !arr.isEmpty else { return 0 }
            return arr[min(arr.count - 1, max(0, Int(Double(arr.count - 1) * p)))]
        }
        let floorY: Double
        if floorPointsWorld.isEmpty {
            floorY = pct(ys, 0.05)
        } else {
            // Identify the LOWEST supported horizontal plane cluster (6cm vertical bins) so elevated tabletops,
            // beds, or shelves covering > 75% of upward surfaces NEVER hijack the room floor elevation!
            let floorYs = floorPointsWorld.map(\.y).sorted()
            let binSize = 0.06
            var bins: [Int: [Double]] = [:]
            for y in floorYs {
                bins[Int(floor(y / binSize)), default: []].append(y)
            }
            let minSupport = max(8, min(20, floorYs.count / 12))
            let sortedBinKeys = bins.keys.sorted()
            var detectedFloorY: Double?
            for b in sortedBinKeys {
                let cluster = (bins[b - 1] ?? []) + (bins[b] ?? []) + (bins[b + 1] ?? [])
                if cluster.count >= minSupport {
                    let sCluster = cluster.sorted()
                    detectedFloorY = sCluster[sCluster.count / 2]
                    break
                }
            }
            floorY = detectedFloorY ?? pct(floorYs, 0.15)
        }
        let ceilY = pct(ys, 0.98)
        let height = max(2.0, min(4.2, ceilY - floorY))

        // Estimate dominant architectural wall angle modulo 90° BEFORE rasterizing so tilted corridors
        // NEVER produce 40-vertex staircase sawtooths!
        var domAngle = 0.0
        if style == .orthogonalPolygon, !wallNormalsWorld.isEmpty {
            var sin4 = 0.0
            var cos4 = 0.0
            for n in wallNormalsWorld {
                let len = hypot(n.x, n.z)
                guard len > 0.5 else { continue }
                let ang = atan2(n.z, n.x)
                sin4 += sin(4.0 * ang)
                cos4 += cos(4.0 * ang)
            }
            if hypot(sin4, cos4) > 1.0 {
                domAngle = 0.25 * atan2(sin4, cos4)
            }
        }

        let cNeg = cos(-domAngle)
        let sNeg = sin(-domAngle)
        let cPos = cos(domAngle)
        let sPos = sin(domAngle)
        func toGridFrame(_ p: SIMD3<Double>) -> SIMD2<Double> {
            SIMD2<Double>(cNeg * p.x - sNeg * p.z, sNeg * p.x + cNeg * p.z)
        }
        func toWorldFrame(_ q: SIMD2<Double>) -> SIMD2<Double> {
            SIMD2<Double>(cPos * q.x - sPos * q.y, sPos * q.x + cPos * q.y)
        }

        let rotFloor = footprintSamples.map(toGridFrame)
        let rotWalls = wallPointsWorld.map(toGridFrame)
        // Always include architectural wall samples when sizing the grid bounds so a partially occluded
        // central floor patch never clips away the surrounding perimeter walls!
        let boundsPts = rotFloor + rotWalls

        let xs = boundsPts.map(\.x).sorted()
        let zs = boundsPts.map(\.y).sorted()
        let minX = pct(xs, 0.01)
        let maxX = pct(xs, 0.99)
        let minZ = pct(zs, 0.01)
        let maxZ = pct(zs, 0.99)
        let spanX = max(0.8, min(18.0, maxX - minX))
        let spanZ = max(0.8, min(18.0, maxZ - minZ))
        let centerGrid = SIMD2<Double>((minX + maxX) * 0.5, (minZ + maxZ) * 0.5)
        let centerXZ = toWorldFrame(centerGrid)

        // Step 1: Rasterize occupied interior/floor points onto padded wall-aligned 2D grid
        let cell = max(0.08, min(0.20, cellSizeMeters))
        let pad = 3
        let cols = min(220, max(10, Int(ceil(spanX / cell)) + pad * 2))
        let rows = min(220, max(10, Int(ceil(spanZ / cell)) + pad * 2))
        let originX = minX - Double(pad) * cell
        let originZ = minZ - Double(pad) * cell

        var grid = [Bool](repeating: false, count: cols * rows)
        for p in rotFloor {
            let cx = Int(floor((p.x - originX) / cell))
            let cz = Int(floor((p.y - originZ) / cell))
            if cx >= 2, cx < cols - 2, cz >= 2, cz < rows - 2 {
                grid[cz * cols + cx] = true
            }
        }
        for p in rotWalls {
            let cx = Int(floor((p.x - originX) / cell))
            let cz = Int(floor((p.y - originZ) / cell))
            if cx >= 2, cx < cols - 2, cz >= 2, cz < rows - 2 {
                grid[cz * cols + cx] = true
            }
        }

        // Step 2: 2-pass morphological closing (~28cm radius) + interior hole fill:
        // Flood-filling exterior from the grid border fills any furniture-occluded floor interior enclosed
        // by perimeter walls while keeping concave U-shaped ("凹字形") and L-shaped exterior cutouts 100% open!
        let d1 = morphOp(grid, cols: cols, rows: rows, dilate: true)
        let d2 = fillInteriorHoles(morphOp(d1, cols: cols, rows: rows, dilate: true), cols: cols, rows: rows)
        let e1 = morphOp(d2, cols: cols, rows: rows, dilate: false)
        var closed = morphOp(e1, cols: cols, rows: rows, dilate: false)

        closed = keepLargestComponent(closed, cols: cols, rows: rows)

        // Step 3: Trace exact boundary edges around occupied grid cells
        guard let polyGrid = traceOuterBoundaryLoop(closed, cols: cols, rows: rows, originX: originX, originZ: originZ, cell: cell),
            polyGrid.count >= 4
        else {
            let hw = spanX * 0.5, hd = spanZ * 0.5
            let rect = [
                RoomPoint2D(x: -hw, z: -hd), RoomPoint2D(x: hw, z: -hd),
                RoomPoint2D(x: hw, z: hd), RoomPoint2D(x: -hw, z: hd),
            ]
            return ExtractedRoomFootprint(
                polygonRoomXZ: rect, widthMeters: spanX, depthMeters: spanZ,
                heightMeters: height, floorYWorld: floorY, centerXZWorld: centerXZ, style: style
            )
        }

        // Step 4: Simplify in wall-aligned grid frame, then rotate back to room-centered world coordinates
        let simplifiedGrid: [SIMD2<Double>]
        switch style {
        case .rawPolygon:
            simplifiedGrid = simplifyClosedPolygon(polyGrid, epsilon: 0.12)
        case .orthogonalPolygon:
            simplifiedGrid = collapseRectilinearNotches(polyGrid, minEdgeMeters: 0.42)
        }

        let polyCenteredWorld = (simplifiedGrid.count >= 3 ? simplifiedGrid : polyGrid).map { toWorldFrame($0) - centerXZ }
        let outXs = polyCenteredWorld.map(\.x)
        let outZs = polyCenteredWorld.map(\.y)
        let outW = max(0.8, (outXs.max() ?? 1.0) - (outXs.min() ?? -1.0))
        let outD = max(0.8, (outZs.max() ?? 1.0) - (outZs.min() ?? -1.0))

        return ExtractedRoomFootprint(
            polygonRoomXZ: polyCenteredWorld.map { RoomPoint2D(x: $0.x, z: $0.y) },
            widthMeters: outW,
            depthMeters: outD,
            heightMeters: height,
            floorYWorld: floorY,
            centerXZWorld: centerXZ,
            style: style
        )
    }

    // MARK: - Grid & Boundary Contour Helpers

    private static func morphOp(_ src: [Bool], cols: Int, rows: Int, dilate: Bool) -> [Bool] {
        var dst = [Bool](repeating: false, count: cols * rows)
        for r in 1..<(rows - 1) {
            for c in 1..<(cols - 1) {
                var val = !dilate
                outer: for dr in -1...1 {
                    for dc in -1...1 {
                        let b = src[(r + dr) * cols + (c + dc)]
                        if dilate && b {
                            val = true
                            break outer
                        }
                        if !dilate && !b {
                            val = false
                            break outer
                        }
                    }
                }
                dst[r * cols + c] = val
            }
        }
        return dst
    }

    /// Fills any empty interior pockets enclosed by scanned walls while leaving all border-reachable exterior cutouts untouched.
    private static func fillInteriorHoles(_ grid: [Bool], cols: Int, rows: Int) -> [Bool] {
        var exterior = [Bool](repeating: false, count: cols * rows)
        var queue: [Int] = []
        queue.reserveCapacity(cols * rows / 2)
        func enqueueIfEmpty(_ x: Int, _ z: Int) {
            let idx = z * cols + x
            if !grid[idx] && !exterior[idx] {
                exterior[idx] = true
                queue.append(idx)
            }
        }
        for x in 0..<cols {
            enqueueIfEmpty(x, 0)
            enqueueIfEmpty(x, rows - 1)
        }
        for z in 0..<rows {
            enqueueIfEmpty(0, z)
            enqueueIfEmpty(cols - 1, z)
        }
        var head = 0
        while head < queue.count {
            let idx = queue[head]
            head += 1
            let x = idx % cols
            let z = idx / cols
            if x > 0 { enqueueIfEmpty(x - 1, z) }
            if x + 1 < cols { enqueueIfEmpty(x + 1, z) }
            if z > 0 { enqueueIfEmpty(x, z - 1) }
            if z + 1 < rows { enqueueIfEmpty(x, z + 1) }
        }
        var out = grid
        for i in 0..<out.count where !exterior[i] {
            out[i] = true
        }
        return out
    }

    private static func keepLargestComponent(_ grid: [Bool], cols: Int, rows: Int) -> [Bool] {
        var visited = [Bool](repeating: false, count: cols * rows)
        var bestCells: [Int] = []
        var queue: [Int] = []

        for idx in 0..<grid.count where grid[idx] && !visited[idx] {
            var comp: [Int] = []
            queue.removeAll(keepingCapacity: true)
            queue.append(idx)
            visited[idx] = true
            var head = 0
            while head < queue.count {
                let cur = queue[head]
                head += 1
                comp.append(cur)
                let r = cur / cols
                let c = cur % cols
                let neighbors = [(r - 1, c), (r + 1, c), (r, c - 1), (r, c + 1)]
                for (nr, nc) in neighbors where nr >= 0 && nr < rows && nc >= 0 && nc < cols {
                    let nIdx = nr * cols + nc
                    if grid[nIdx] && !visited[nIdx] {
                        visited[nIdx] = true
                        queue.append(nIdx)
                    }
                }
            }
            if comp.count > bestCells.count {
                bestCells = comp
            }
        }

        var out = [Bool](repeating: false, count: cols * rows)
        for idx in bestCells { out[idx] = true }
        return out
    }

    private struct GridVertex: Hashable {
        let x: Int
        let z: Int
    }

    /// Extracts the longest closed outer boundary polygon from the occupied 2D grid cells.
    private static func traceOuterBoundaryLoop(
        _ grid: [Bool], cols: Int, rows: Int, originX: Double, originZ: Double, cell: Double
    ) -> [SIMD2<Double>]? {
        // Emit directed boundary edges around occupied cells (CCW in grid coordinates)
        var adj: [GridVertex: [GridVertex]] = [:]
        for r in 0..<rows {
            for c in 0..<cols where grid[r * cols + c] {
                let up = (r > 0) ? grid[(r - 1) * cols + c] : false
                let down = (r + 1 < rows) ? grid[(r + 1) * cols + c] : false
                let left = (c > 0) ? grid[r * cols + (c - 1)] : false
                let right = (c + 1 < cols) ? grid[r * cols + (c + 1)] : false

                if !up {
                    adj[GridVertex(x: c, z: r), default: []].append(GridVertex(x: c + 1, z: r))
                }
                if !right {
                    adj[GridVertex(x: c + 1, z: r), default: []].append(GridVertex(x: c + 1, z: r + 1))
                }
                if !down {
                    adj[GridVertex(x: c + 1, z: r + 1), default: []].append(GridVertex(x: c, z: r + 1))
                }
                if !left {
                    adj[GridVertex(x: c, z: r + 1), default: []].append(GridVertex(x: c, z: r))
                }
            }
        }

        // Trace closed loops and keep the largest-perimeter loop (outer wall boundary, ignoring any tiny inner pillar hole)
        var usedEdges = Set<String>()
        func edgeKey(_ a: GridVertex, _ b: GridVertex) -> String { "\(a.x),\(a.z)->\(b.x),\(b.z)" }

        var bestLoop: [GridVertex] = []
        for (startV, nexts) in adj {
            for firstNext in nexts {
                let fk = edgeKey(startV, firstNext)
                if usedEdges.contains(fk) { continue }
                var loop: [GridVertex] = [startV]
                usedEdges.insert(fk)
                var prev = startV
                var cur = firstNext
                var guardSteps = 0
                while cur != startV && guardSteps < 4000 {
                    guardSteps += 1
                    loop.append(cur)
                    guard let cands = adj[cur], !cands.isEmpty else { break }
                    // Prefer turning left/straight to stay on outer contour cleanly at pinch vertices
                    let dx = cur.x - prev.x
                    let dz = cur.z - prev.z
                    let chosen =
                        cands.first { cand in
                            !usedEdges.contains(edgeKey(cur, cand)) && ((cand.x - cur.x) * dz - (cand.z - cur.z) * dx) >= 0
                        }
                        ?? cands.first { !usedEdges.contains(edgeKey(cur, $0)) }
                    guard let nxt = chosen else { break }
                    usedEdges.insert(edgeKey(cur, nxt))
                    prev = cur
                    cur = nxt
                }
                if cur == startV && loop.count > bestLoop.count {
                    bestLoop = loop
                }
            }
        }

        guard bestLoop.count >= 4 else { return nil }

        // Remove collinear grid-step vertices along straight runs first
        var compact: [GridVertex] = []
        let n = bestLoop.count
        for i in 0..<n {
            let pPrev = bestLoop[(i - 1 + n) % n]
            let pCur = bestLoop[i]
            let pNext = bestLoop[(i + 1) % n]
            let cross = (pCur.x - pPrev.x) * (pNext.z - pCur.z) - (pCur.z - pPrev.z) * (pNext.x - pCur.x)
            if cross != 0 {
                compact.append(pCur)
            }
        }
        return compact.map { v in
            SIMD2<Double>(originX + Double(v.x) * cell, originZ + Double(v.z) * cell)
        }
    }

    private static func simplifyClosedPolygon(_ pts: [SIMD2<Double>], epsilon: Double) -> [SIMD2<Double>] {
        guard pts.count > 4 else { return pts }
        // Split at farthest pair of vertices and run Douglas-Peucker on both halves
        var bestI = 0
        var bestJ = pts.count / 2
        var bestDistSq = -1.0
        for i in 0..<pts.count {
            for j in (i + 1)..<pts.count {
                let d2 = simd_distance_squared(pts[i], pts[j])
                if d2 > bestDistSq {
                    bestDistSq = d2
                    bestI = i
                    bestJ = j
                }
            }
        }
        let half1 = Array(pts[bestI...bestJ])
        let half2 = Array(pts[bestJ...]) + Array(pts[...bestI])
        let s1 = douglasPeucker(half1, epsilon: epsilon)
        let s2 = douglasPeucker(half2, epsilon: epsilon)
        let merged = s1.dropLast() + s2.dropLast()
        // Drop tiny degenerate edges < 12cm
        var cleaned: [SIMD2<Double>] = []
        for p in merged {
            if let last = cleaned.last, simd_distance(last, p) < 0.12 { continue }
            cleaned.append(p)
        }
        if cleaned.count >= 2, let first = cleaned.first, let last = cleaned.last, simd_distance(first, last) < 0.12 {
            cleaned.removeLast()
        }
        return cleaned.count >= 3 ? cleaned : pts
    }

    private static func douglasPeucker(_ pts: [SIMD2<Double>], epsilon: Double) -> [SIMD2<Double>] {
        guard pts.count > 2 else { return pts }
        let a = pts.first!
        let b = pts.last!
        let ab = b - a
        let len = simd_length(ab)
        var maxDist = -1.0
        var splitIdx = 0
        for i in 1..<(pts.count - 1) {
            let d: Double
            if len < 1e-9 {
                d = simd_distance(pts[i], a)
            } else {
                let cross = abs((pts[i].x - a.x) * ab.y - (pts[i].y - a.y) * ab.x)
                d = cross / len
            }
            if d > maxDist {
                maxDist = d
                splitIdx = i
            }
        }
        if maxDist > epsilon {
            let left = douglasPeucker(Array(pts[...splitIdx]), epsilon: epsilon)
            let right = douglasPeucker(Array(pts[splitIdx...]), epsilon: epsilon)
            return Array(left.dropLast()) + right
        }
        return [a, b]
    }

    /// Iteratively collapses short stair-step notches (< `minEdgeMeters`) on a rectilinear grid contour
    /// while strictly preserving exact 90° corners and large concave U/L-shaped corridor cutouts!
    private static func collapseRectilinearNotches(_ rawPts: [SIMD2<Double>], minEdgeMeters: Double) -> [SIMD2<Double>] {
        var pts = rawPts
        var changed = true
        var passes = 0
        while changed && pts.count > 4 && passes < 40 {
            changed = false
            passes += 1
            // Remove zero-length or collinear vertices first
            var dedup: [SIMD2<Double>] = []
            for i in 0..<pts.count {
                let prev = pts[(i - 1 + pts.count) % pts.count]
                let cur = pts[i]
                let next = pts[(i + 1) % pts.count]
                let v1 = cur - prev
                let v2 = next - cur
                if simd_length(v1) < 1e-4 || simd_length(v2) < 1e-4 { continue }
                let cross = abs(v1.x * v2.y - v1.y * v2.x)
                if cross > 1e-4 * simd_length(v1) * simd_length(v2) {
                    dedup.append(cur)
                }
            }
            if dedup.count < 4 { break }
            pts = dedup

            // Find the shortest edge < minEdgeMeters and snap its adjacent perpendicular walls to their longer wall line!
            var shortestIdx = -1
            var shortestLen = minEdgeMeters
            let n = pts.count
            for i in 0..<n {
                let l = simd_distance(pts[i], pts[(i + 1) % n])
                if l < shortestLen {
                    shortestLen = l
                    shortestIdx = i
                }
            }
            guard shortestIdx >= 0 else { break }

            let iPrev = (shortestIdx - 1 + n) % n
            let i0 = shortestIdx
            let i1 = (shortestIdx + 1) % n
            let iNext = (shortestIdx + 2) % n

            let dEdge = pts[i1] - pts[i0]
            let isHorizStep = abs(dEdge.x) >= abs(dEdge.y)
            let lenBefore = simd_distance(pts[iPrev], pts[i0])
            let lenAfter = simd_distance(pts[i1], pts[iNext])

            if isHorizStep {
                // Edge (i0->i1) is a short horizontal jog between two vertical walls -> align both to the longer vertical wall's X!
                let targetX = (lenBefore >= lenAfter) ? pts[i0].x : pts[i1].x
                pts[iPrev].x = targetX
                pts[i0].x = targetX
                pts[i1].x = targetX
                pts[iNext].x = targetX
            } else {
                // Edge (i0->i1) is a short vertical jog between two horizontal walls -> align both to the longer horizontal wall's Y!
                let targetY = (lenBefore >= lenAfter) ? pts[i0].y : pts[i1].y
                pts[iPrev].y = targetY
                pts[i0].y = targetY
                pts[i1].y = targetY
                pts[iNext].y = targetY
            }
            changed = true
        }

        // Final collinear cleanup
        var finalPts: [SIMD2<Double>] = []
        let m = pts.count
        for i in 0..<m {
            let prev = pts[(i - 1 + m) % m]
            let cur = pts[i]
            let next = pts[(i + 1) % m]
            let v1 = cur - prev
            let v2 = next - cur
            let l1 = simd_length(v1)
            let l2 = simd_length(v2)
            if l1 < 0.05 || l2 < 0.05 { continue }
            if abs(v1.x * v2.y - v1.y * v2.x) > 1e-3 * l1 * l2 {
                finalPts.append(cur)
            }
        }
        return finalPts.count >= 4 ? finalPts : pts
    }
}
