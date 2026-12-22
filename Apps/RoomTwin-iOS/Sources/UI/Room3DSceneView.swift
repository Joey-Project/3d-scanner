import RoomTwinCore
import SceneKit
import SwiftUI
import UIKit
import simd

/// Interactive 3D Room Perspective Viewer (SceneKit):
/// - Renders true concave/orthogonal room floor polygon (ear-clipping triangulated) + 0.5m grid
/// - Renders translucent/cutaway architectural walls at TRUE room ceiling height (`room.heightMeters`)
/// - Cuts out real hollow 3D doorway & window openings at their true `floorOffsetMeters` & `heightMeters`
/// - Displays ceiling outline + vertical height elevation markers (0m / 1m / 2m / Ceiling H)
/// - Renders placed 3D furniture with real baked textures (when cached), collision outlines, and tap-to-select!
struct Room3DSceneView: UIViewRepresentable {
    let room: RoomShellRecord
    let instances: [RoomObjectInstance]
    let collisionMap: [String: InstanceCollisionReport]
    let selectedInstanceId: String?
    let cutawayWalls: Bool
    let resetTrigger: Int
    var onSelectInstance: ((String) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(onSelectInstance: onSelectInstance)
    }

    func makeUIView(context: Context) -> SCNView {
        let scnView = SCNView()
        scnView.backgroundColor = UIColor(red: 0.06, green: 0.08, blue: 0.12, alpha: 1.0)
        scnView.antialiasingMode = .multisampling4X
        scnView.allowsCameraControl = true
        scnView.autoenablesDefaultLighting = false
        scnView.defaultCameraController.interactionMode = .orbitTurntable
        scnView.defaultCameraController.inertiaEnabled = true
        scnView.defaultCameraController.maximumVerticalAngle = 86
        scnView.defaultCameraController.minimumVerticalAngle = 4

        let scene = SCNScene()
        scnView.scene = scene

        // Studio lighting (soft ambient + crisp key light + subtle fill light)
        let ambientNode = SCNNode()
        ambientNode.light = SCNLight()
        ambientNode.light?.type = .ambient
        ambientNode.light?.intensity = 650
        ambientNode.light?.color = UIColor(white: 0.92, alpha: 1.0)
        scene.rootNode.addChildNode(ambientNode)

        let keyLight = SCNNode()
        keyLight.light = SCNLight()
        keyLight.light?.type = .directional
        keyLight.light?.intensity = 820
        keyLight.light?.color = UIColor.white
        keyLight.eulerAngles = SCNVector3(-Float.pi * 0.35, Float.pi * 0.22, 0)
        scene.rootNode.addChildNode(keyLight)

        let fillLight = SCNNode()
        fillLight.light = SCNLight()
        fillLight.light?.type = .directional
        fillLight.light?.intensity = 340
        fillLight.light?.color = UIColor(red: 0.78, green: 0.88, blue: 1.0, alpha: 1.0)
        fillLight.eulerAngles = SCNVector3(-Float.pi * 0.20, -Float.pi * 0.75, 0)
        scene.rootNode.addChildNode(fillLight)

        let contentRoot = SCNNode()
        contentRoot.name = "RoomContentRoot"
        scene.rootNode.addChildNode(contentRoot)

        let camNode = SCNNode()
        camNode.name = "Room3DCamera"
        let cam = SCNCamera()
        cam.fieldOfView = 46
        cam.zNear = 0.05
        cam.zFar = 60.0
        camNode.camera = cam
        scene.rootNode.addChildNode(camNode)
        scnView.pointOfView = camNode

        context.coordinator.scnView = scnView
        context.coordinator.contentRoot = contentRoot
        context.coordinator.cameraNode = camNode
        context.coordinator.rebuildContent(
            room: room,
            instances: instances,
            collisionMap: collisionMap,
            selectedInstanceId: selectedInstanceId,
            cutawayWalls: cutawayWalls,
            reframeCamera: true
        )

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.numberOfTapsRequired = 1
        scnView.addGestureRecognizer(tap)

        let dblTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        dblTap.numberOfTapsRequired = 2
        tap.require(toFail: dblTap)
        scnView.addGestureRecognizer(dblTap)

        return scnView
    }

    func updateUIView(_ scnView: SCNView, context: Context) {
        context.coordinator.onSelectInstance = onSelectInstance
        let shouldReframe = (context.coordinator.lastResetTrigger != resetTrigger)
        context.coordinator.lastResetTrigger = resetTrigger
        context.coordinator.rebuildContent(
            room: room,
            instances: instances,
            collisionMap: collisionMap,
            selectedInstanceId: selectedInstanceId,
            cutawayWalls: cutawayWalls,
            reframeCamera: shouldReframe
        )
    }

    @MainActor
    final class Coordinator: NSObject {
        weak var scnView: SCNView?
        var contentRoot: SCNNode?
        var cameraNode: SCNNode?
        var onSelectInstance: ((String) -> Void)?
        var lastResetTrigger: Int = 0
        private var lastFingerprint: String = ""
        private var lastRoomBoundsCenter = SIMD3<Float>(0, 1.0, 0)
        private var lastRoomRadius: Float = 3.0
        private var textureCache: [String: BakedObjectTextures] = [:]

        init(onSelectInstance: ((String) -> Void)?) {
            self.onSelectInstance = onSelectInstance
        }

        func rebuildContent(
            room: RoomShellRecord,
            instances: [RoomObjectInstance],
            collisionMap: [String: InstanceCollisionReport],
            selectedInstanceId: String?,
            cutawayWalls: Bool,
            reframeCamera: Bool
        ) {
            let fp = makeFingerprint(
                room: room,
                instances: instances,
                collisionMap: collisionMap,
                selectedInstanceId: selectedInstanceId,
                cutawayWalls: cutawayWalls
            )
            if fp == lastFingerprint && !reframeCamera {
                return
            }
            lastFingerprint = fp

            guard let root = contentRoot else { return }
            for child in root.childNodes {
                child.removeFromParentNode()
            }

            let poly = room.effectivePolygonXZ()
            guard poly.count >= 3 else { return }

            let minX = poly.map(\.x).min() ?? -2.0
            let maxX = poly.map(\.x).max() ?? 2.0
            let minZ = poly.map(\.y).min() ?? -2.0
            let maxZ = poly.map(\.y).max() ?? 2.0
            let midX = Float((minX + maxX) * 0.5)
            let midZ = Float((minZ + maxZ) * 0.5)
            let span = Float(max(maxX - minX, maxZ - minZ, 2.0))
            let roomH = Float(max(1.8, room.heightMeters))
            lastRoomBoundsCenter = SIMD3<Float>(midX, roomH * 0.35, midZ)
            lastRoomRadius = max(2.0, span * 0.85)

            // 1. True Concave/Orthogonal Floor Polygon + 0.5m Floor Grid
            root.addChildNode(buildFloorNode(polygon: poly))
            root.addChildNode(buildFloorGridNode(minX: minX, maxX: maxX, minZ: minZ, maxZ: maxZ, polygon: poly))

            // 2. Architectural Perimeter Walls at TRUE Ceiling Height with Real Hollow Doorway/Window Cutouts
            let wallHeight = cutawayWalls ? min(roomH, max(1.45, roomH * 0.65)) : roomH
            let wallAlpha: CGFloat = cutawayWalls ? 0.30 : 0.42
            root.addChildNode(
                buildPerimeterWallsNode(
                    room: room,
                    polygon: poly,
                    displayWallHeight: wallHeight,
                    fullCeilingHeight: roomH,
                    wallAlpha: wallAlpha
                )
            )

            // 3. Ceiling Outline & Vertical Height Elevation Ruler (0m / 1m / 2m / Ceiling H)
            root.addChildNode(buildHeightRulerAndCeilingNode(polygon: poly, ceilingH: roomH))

            // 4. Placed 3D Furniture Instances (with real baked textures if cached!)
            for inst in instances {
                let status = collisionMap[inst.id]?.status ?? .pass
                let isSel = (inst.id == selectedInstanceId)
                root.addChildNode(buildFurnitureNode(inst: inst, status: status, isSelected: isSel))
            }

            if reframeCamera {
                reframeCameraToRoom()
            }
        }

        private func reframeCameraToRoom() {
            guard let camNode = cameraNode, let scnView else { return }
            let dist = max(3.6, lastRoomRadius * 1.95)
            let camPos = SIMD3<Float>(
                lastRoomBoundsCenter.x + dist * 0.58,
                lastRoomBoundsCenter.y + dist * 0.68,
                lastRoomBoundsCenter.z + dist * 0.72
            )
            camNode.simdPosition = camPos
            camNode.simdLook(at: lastRoomBoundsCenter)
            scnView.defaultCameraController.target = SCNVector3(
                lastRoomBoundsCenter.x, lastRoomBoundsCenter.y, lastRoomBoundsCenter.z)
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            reframeCameraToRoom()
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let scnView else { return }
            let loc = gesture.location(in: scnView)
            let hits = scnView.hitTest(loc, options: [.searchMode: SCNHitTestSearchMode.all.rawValue])
            for hit in hits {
                var cur: SCNNode? = hit.node
                while let n = cur {
                    if let name = n.name, name.hasPrefix("Furniture_") {
                        let id = String(name.dropFirst("Furniture_".count))
                        onSelectInstance?(id)
                        return
                    }
                    cur = n.parent
                }
            }
        }

        // MARK: - Scene Geometry Builders

        private func buildFloorNode(polygon: [SIMD2<Double>]) -> SCNNode {
            let tris = PlacementGravityEngine.triangulateSimplePolygonXZ(polygon)
            var verts: [SCNVector3] = []
            var norms: [SCNVector3] = []
            var indices: [UInt32] = []

            for (i0, i1, i2) in tris {
                let p0 = polygon[i0]
                let p1 = polygon[i1]
                let p2 = polygon[i2]
                let v0 = SIMD3<Float>(Float(p0.x), 0, Float(p0.y))
                let v1 = SIMD3<Float>(Float(p1.x), 0, Float(p1.y))
                let v2 = SIMD3<Float>(Float(p2.x), 0, Float(p2.y))
                let crossY = simd_cross(v1 - v0, v2 - v0).y
                let base = UInt32(verts.count)
                verts.append(SCNVector3(v0.x, 0, v0.z))
                if crossY >= 0 {
                    verts.append(SCNVector3(v1.x, 0, v1.z))
                    verts.append(SCNVector3(v2.x, 0, v2.z))
                } else {
                    verts.append(SCNVector3(v2.x, 0, v2.z))
                    verts.append(SCNVector3(v1.x, 0, v1.z))
                }
                norms.append(SCNVector3(0, 1, 0))
                norms.append(SCNVector3(0, 1, 0))
                norms.append(SCNVector3(0, 1, 0))
                indices.append(base)
                indices.append(base + 1)
                indices.append(base + 2)
            }

            let vSrc = SCNGeometrySource(vertices: verts)
            let nSrc = SCNGeometrySource(normals: norms)
            let elem = SCNGeometryElement(indices: indices, primitiveType: .triangles)
            let geom = SCNGeometry(sources: [vSrc, nSrc], elements: [elem])
            let mat = SCNMaterial()
            mat.diffuse.contents = UIColor(red: 0.14, green: 0.17, blue: 0.23, alpha: 1.0)
            mat.roughness.contents = 0.85
            mat.isDoubleSided = true
            geom.materials = [mat]
            return SCNNode(geometry: geom)
        }

        private func buildFloorGridNode(
            minX: Double, maxX: Double, minZ: Double, maxZ: Double, polygon: [SIMD2<Double>]
        ) -> SCNNode {
            func isInside(_ p: SIMD2<Double>) -> Bool {
                var inside = false
                let n = polygon.count
                var j = n - 1
                for i in 0..<n {
                    let pi = polygon[i]
                    let pj = polygon[j]
                    let hit =
                        ((pi.y > p.y) != (pj.y > p.y))
                        && (p.x < (pj.x - pi.x) * (p.y - pi.y) / max(1e-12, abs(pj.y - pi.y)) * (pj.y > pi.y ? 1.0 : -1.0) + pi.x)
                    if hit { inside.toggle() }
                    j = i
                }
                return inside
            }
            var lineVerts: [SCNVector3] = []
            var lineIndices: [UInt32] = []
            let step = 0.5
            let subStep = 0.10
            let y: Float = 0.003

            var x = ceil(minX / step) * step
            while x <= maxX {
                var z = minZ
                while z < maxZ {
                    let zNext = min(maxZ, z + subStep)
                    if isInside(SIMD2(x, 0.5 * (z + zNext))) {
                        let base = UInt32(lineVerts.count)
                        lineVerts.append(SCNVector3(Float(x), y, Float(z)))
                        lineVerts.append(SCNVector3(Float(x), y, Float(zNext)))
                        lineIndices.append(base)
                        lineIndices.append(base + 1)
                    }
                    z = zNext
                }
                x += step
            }
            var z = ceil(minZ / step) * step
            while z <= maxZ {
                var gx = minX
                while gx < maxX {
                    let xNext = min(maxX, gx + subStep)
                    if isInside(SIMD2(0.5 * (gx + xNext), z)) {
                        let base = UInt32(lineVerts.count)
                        lineVerts.append(SCNVector3(Float(gx), y, Float(z)))
                        lineVerts.append(SCNVector3(Float(xNext), y, Float(z)))
                        lineIndices.append(base)
                        lineIndices.append(base + 1)
                    }
                    gx = xNext
                }
                z += step
            }

            // Perimeter floor outline in crisp slate-cyan
            let n = polygon.count
            for i in 0..<n {
                let a = polygon[i]
                let b = polygon[(i + 1) % n]
                let base = UInt32(lineVerts.count)
                lineVerts.append(SCNVector3(Float(a.x), y + 0.002, Float(a.y)))
                lineVerts.append(SCNVector3(Float(b.x), y + 0.002, Float(b.y)))
                lineIndices.append(base)
                lineIndices.append(base + 1)
            }

            guard !lineIndices.isEmpty else { return SCNNode() }
            let src = SCNGeometrySource(vertices: lineVerts)
            let elem = SCNGeometryElement(indices: lineIndices, primitiveType: .line)
            let geom = SCNGeometry(sources: [src], elements: [elem])
            let mat = SCNMaterial()
            mat.diffuse.contents = UIColor(white: 0.45, alpha: 0.35)
            mat.lightingModel = .constant
            geom.materials = [mat]
            return SCNNode(geometry: geom)
        }

        private func buildPerimeterWallsNode(
            room: RoomShellRecord,
            polygon: [SIMD2<Double>],
            displayWallHeight: Float,
            fullCeilingHeight: Float,
            wallAlpha: CGFloat
        ) -> SCNNode {
            let wallsParent = SCNNode()
            let wallMat = SCNMaterial()
            wallMat.diffuse.contents = UIColor(red: 0.72, green: 0.80, blue: 0.90, alpha: wallAlpha)
            wallMat.roughness.contents = 0.7
            wallMat.isDoubleSided = true
            wallMat.writesToDepthBuffer = false

            let doorFrameMat = SCNMaterial()
            doorFrameMat.diffuse.contents = UIColor.systemOrange.withAlphaComponent(0.92)
            doorFrameMat.lightingModel = .constant

            let windowFrameMat = SCNMaterial()
            windowFrameMat.diffuse.contents = UIColor.systemCyan.withAlphaComponent(0.92)
            windowFrameMat.lightingModel = .constant

            let wallThickness: CGFloat = 0.045
            let n = polygon.count

            struct WallCutout {
                let op: RoomOpeningRecord
                let t0: Double
                let t1: Double
                let y0: Double
                let y1: Double
            }

            for i in 0..<n {
                let a = polygon[i]
                let b = polygon[(i + 1) % n]
                let ab = b - a
                let segLen = simd_length(ab)
                guard segLen > 0.05 else { continue }
                let dir = ab / segLen
                let yaw = Float(-atan2(dir.y, dir.x))

                var cutouts: [WallCutout] = []
                for op in room.openings {
                    let s = SIMD2<Double>(op.startX, op.startZ)
                    let e = SIMD2<Double>(op.endX, op.endZ)
                    let mid = (s + e) * 0.5
                    let tMid = simd_dot(mid - a, dir)
                    guard tMid >= -0.25 && tMid <= segLen + 0.25 else { continue }
                    let proj = a + dir * max(0.0, min(segLen, tMid))
                    guard simd_distance(mid, proj) <= 0.35 else { continue }
                    let tS = max(0.0, min(segLen, simd_dot(s - a, dir)))
                    let tE = max(0.0, min(segLen, simd_dot(e - a, dir)))
                    let t0 = min(tS, tE)
                    let t1 = max(tS, tE)
                    guard t1 - t0 >= 0.15 else { continue }
                    let y0 = max(0.0, min(Double(fullCeilingHeight), op.floorOffsetMeters))
                    let y1 = max(y0 + 0.05, min(Double(fullCeilingHeight), op.floorOffsetMeters + op.heightMeters))
                    cutouts.append(WallCutout(op: op, t0: t0, t1: t1, y0: y0, y1: y1))
                }

                // Partition wall cleanly via 2D rectilinear grid around ALL opening cutouts (supports stacked door+window!)
                func dedupSorted(_ vals: [Double]) -> [Double] {
                    var out: [Double] = []
                    for v in vals.sorted() {
                        if let last = out.last, abs(v - last) < 0.01 { continue }
                        out.append(v)
                    }
                    return out
                }
                let wallTopD = Double(displayWallHeight)
                let xBreaks = dedupSorted([0.0, segLen] + cutouts.flatMap { [$0.t0, $0.t1] })
                let yBreaks = dedupSorted(
                    [0.0, wallTopD]
                        + cutouts.flatMap { [min(wallTopD, $0.y0), min(wallTopD, $0.y1)] }
                )

                for xi in 0..<(xBreaks.count - 1) {
                    let x0 = xBreaks[xi]
                    let x1 = xBreaks[xi + 1]
                    let cw = x1 - x0
                    guard cw > 0.02 else { continue }
                    let xm = 0.5 * (x0 + x1)
                    let pos2 = a + dir * xm
                    for yi in 0..<(yBreaks.count - 1) {
                        let y0 = yBreaks[yi]
                        let y1 = yBreaks[yi + 1]
                        let ch = y1 - y0
                        guard ch > 0.02 else { continue }
                        let ym = 0.5 * (y0 + y1)
                        let insideCutout = cutouts.contains { c in
                            xm > c.t0 && xm < c.t1 && ym > c.y0 && ym < c.y1
                        }
                        if insideCutout { continue }
                        let box = SCNBox(
                            width: CGFloat(cw),
                            height: CGFloat(ch),
                            length: wallThickness,
                            chamferRadius: 0
                        )
                        box.materials = [wallMat]
                        let node = SCNNode(geometry: box)
                        node.position = SCNVector3(Float(pos2.x), Float(ym), Float(pos2.y))
                        node.eulerAngles = SCNVector3(0, yaw, 0)
                        wallsParent.addChildNode(node)
                    }
                }

                // Render full-height architectural doorway/window 3D casings (true sill & lintel elevation!)
                for cut in cutouts {
                    let fMat = (cut.op.kind == .doorway) ? doorFrameMat : windowFrameMat
                    let cutW = cut.t1 - cut.t0
                    let openH = max(0.10, cut.y1 - cut.y0)
                    let frameThick: CGFloat = 0.035
                    let frameDepth: CGFloat = wallThickness + 0.025
                    let leftPos = a + dir * cut.t0
                    let rightPos = a + dir * cut.t1
                    let midPos = a + dir * (0.5 * (cut.t0 + cut.t1))

                    // Left & right jamb pillars
                    for jp in [leftPos, rightPos] {
                        let jamb = SCNBox(width: frameThick, height: CGFloat(openH), length: frameDepth, chamferRadius: 0)
                        jamb.materials = [fMat]
                        let jNode = SCNNode(geometry: jamb)
                        jNode.position = SCNVector3(Float(jp.x), Float(cut.y0 + openH * 0.5), Float(jp.y))
                        jNode.eulerAngles = SCNVector3(0, yaw, 0)
                        wallsParent.addChildNode(jNode)
                    }
                    // Top lintel header bar at true lintel height
                    let header = SCNBox(width: CGFloat(cutW), height: frameThick, length: frameDepth, chamferRadius: 0)
                    header.materials = [fMat]
                    let hNode = SCNNode(geometry: header)
                    hNode.position = SCNVector3(Float(midPos.x), Float(cut.y1), Float(midPos.y))
                    hNode.eulerAngles = SCNVector3(0, yaw, 0)
                    wallsParent.addChildNode(hNode)
                    // Bottom sill bar (for windows) or threshold line (for doorways)
                    let sill = SCNBox(width: CGFloat(cutW), height: frameThick * 0.8, length: frameDepth, chamferRadius: 0)
                    sill.materials = [fMat]
                    let sNode = SCNNode(geometry: sill)
                    sNode.position = SCNVector3(Float(midPos.x), Float(cut.y0 + 0.015), Float(midPos.y))
                    sNode.eulerAngles = SCNVector3(0, yaw, 0)
                    wallsParent.addChildNode(sNode)

                    // Floating 3D opening height label at lintel
                    let labelNode = makeBillboardLabel(
                        text: String(format: "%@ %.2f×%.2fm", cut.op.label, cutW, openH),
                        color: cut.op.kind == .doorway ? .systemOrange : .systemCyan
                    )
                    labelNode.position = SCNVector3(Float(midPos.x), Float(cut.y1) + 0.14, Float(midPos.y))
                    wallsParent.addChildNode(labelNode)
                }
            }
            return wallsParent
        }

        private func buildHeightRulerAndCeilingNode(polygon: [SIMD2<Double>], ceilingH: Float) -> SCNNode {
            let group = SCNNode()
            var verts: [SCNVector3] = []
            var indices: [UInt32] = []
            let n = polygon.count

            // Ceiling ring & corner vertical height posts at exact `ceilingH`
            for i in 0..<n {
                let a = polygon[i]
                let b = polygon[(i + 1) % n]
                // Ceiling horizontal edge
                let base0 = UInt32(verts.count)
                verts.append(SCNVector3(Float(a.x), ceilingH, Float(a.y)))
                verts.append(SCNVector3(Float(b.x), ceilingH, Float(b.y)))
                indices.append(base0)
                indices.append(base0 + 1)
                // Vertical corner post from floor (0m) to ceiling (ceilingH)
                let base1 = UInt32(verts.count)
                verts.append(SCNVector3(Float(a.x), 0, Float(a.y)))
                verts.append(SCNVector3(Float(a.x), ceilingH, Float(a.y)))
                indices.append(base1)
                indices.append(base1 + 1)
            }

            // Height reference lines at 1.0m & 2.0m on first corner post
            if let corner = polygon.first {
                let cx = Float(corner.x)
                let cz = Float(corner.y)
                for hMark in [1.0, 2.0] where Float(hMark) < ceilingH - 0.15 {
                    let lbl = makeBillboardLabel(text: String(format: "%.1fm", hMark), color: .lightGray)
                    lbl.position = SCNVector3(cx, Float(hMark), cz)
                    group.addChildNode(lbl)
                }
                let ceilLbl = makeBillboardLabel(
                    text: String(format: "层高 %.2fm", ceilingH),
                    color: UIColor(red: 0.45, green: 0.92, blue: 1.0, alpha: 1.0)
                )
                ceilLbl.position = SCNVector3(cx, ceilingH + 0.14, cz)
                group.addChildNode(ceilLbl)
            }

            let src = SCNGeometrySource(vertices: verts)
            let elem = SCNGeometryElement(indices: indices, primitiveType: .line)
            let geom = SCNGeometry(sources: [src], elements: [elem])
            let mat = SCNMaterial()
            mat.diffuse.contents = UIColor(red: 0.45, green: 0.85, blue: 1.0, alpha: 0.55)
            mat.lightingModel = .constant
            geom.materials = [mat]
            group.addChildNode(SCNNode(geometry: geom))
            return group
        }

        private func buildFurnitureNode(
            inst: RoomObjectInstance,
            status: FitDecisionStatus,
            isSelected: Bool
        ) -> SCNNode {
            let container = SCNNode()
            container.name = "Furniture_\(inst.id)"
            container.position = SCNVector3(Float(inst.xMeters), Float(inst.yMeters), Float(inst.zMeters))
            container.eulerAngles = SCNVector3(0, Float(inst.yawRadians), 0)

            let w = CGFloat(max(0.04, inst.widthMeters))
            let h = CGFloat(max(0.04, inst.heightMeters))
            let d = CGFloat(max(0.04, inst.depthMeters))
            let box = SCNBox(width: w, height: h, length: d, chamferRadius: 0.004)

            let statusColor: UIColor = {
                switch status {
                case .pass: return .systemGreen
                case .marginalNeedsRemeasure: return .systemOrange
                case .fail: return .systemRed
                case .blockedByUnknown: return .systemPurple
                }
            }()

            // Try loading real baked 6-face textures for this personal asset
            let cachedTex: BakedObjectTextures? = {
                if let hit = textureCache[inst.assetId] { return hit }
                if let loaded = SurfaceTextureBaker.loadAssetTextures(assetId: inst.assetId) {
                    textureCache[inst.assetId] = loaded
                    return loaded
                }
                return nil
            }()

            if let tex = cachedTex {
                // SCNBox material order: [front(+Z), right(+X), back(-Z), left(-X), top(+Y), bottom(-Y)]
                let faceOrder: [PrimitiveFace] = [.frontPosZ, .rightPosX, .backNegZ, .leftNegX, .topPosY, .bottomNegY]
                box.materials = faceOrder.map { face in
                    let mat = SCNMaterial()
                    if let img = tex.faceImages[face] {
                        mat.diffuse.contents = img
                    } else {
                        mat.diffuse.contents = statusColor.withAlphaComponent(0.65)
                    }
                    mat.roughness.contents = 0.72
                    if isSelected {
                        mat.emission.contents = UIColor.white.withAlphaComponent(0.14)
                    }
                    return mat
                }
            } else {
                let mat = SCNMaterial()
                mat.diffuse.contents = statusColor.withAlphaComponent(isSelected ? 0.85 : 0.62)
                mat.roughness.contents = 0.55
                box.materials = [mat]
            }

            let bodyNode = SCNNode(geometry: box)
            bodyNode.position = SCNVector3(0, Float(h) * 0.5, 0)
            container.addChildNode(bodyNode)

            // Crisp selection / collision status wireframe box
            let wireNode = makeWireframeBox(
                width: Float(w) + 0.006,
                height: Float(h) + 0.006,
                depth: Float(d) + 0.006,
                color: isSelected ? .white : statusColor
            )
            wireNode.position = SCNVector3(0, Float(h) * 0.5, 0)
            container.addChildNode(wireNode)

            // Door / drawer swing sweep pad (+Z front)
            if inst.swingOpenEnabled && inst.swingClearanceMeters > 0.05 {
                let sw = CGFloat(inst.swingClearanceMeters)
                let sweepBox = SCNBox(width: w, height: 0.012, length: sw, chamferRadius: 0)
                let sMat = SCNMaterial()
                sMat.diffuse.contents = UIColor.systemOrange.withAlphaComponent(0.28)
                sMat.lightingModel = .constant
                sweepBox.materials = [sMat]
                let sNode = SCNNode(geometry: sweepBox)
                sNode.position = SCNVector3(0, 0.01, Float(d + sw) * 0.5)
                container.addChildNode(sNode)
            }

            // Floating name + height readout above furniture
            let elevTag =
                inst.yMeters > 0.02
                ? String(format: "离地%.2fm ", inst.yMeters)
                : ""
            let label = makeBillboardLabel(
                text: String(format: "%@ %@(高%.2fm)", inst.name, elevTag, inst.heightMeters),
                color: isSelected ? .white : statusColor
            )
            label.position = SCNVector3(0, Float(h) + 0.14, 0)
            container.addChildNode(label)

            return container
        }

        private func makeWireframeBox(width w: Float, height h: Float, depth d: Float, color: UIColor) -> SCNNode {
            let hx = w * 0.5, hy = h * 0.5, hz = d * 0.5
            let corners: [SCNVector3] = [
                SCNVector3(-hx, -hy, -hz), SCNVector3(hx, -hy, -hz),
                SCNVector3(hx, -hy, hz), SCNVector3(-hx, -hy, hz),
                SCNVector3(-hx, hy, -hz), SCNVector3(hx, hy, -hz),
                SCNVector3(hx, hy, hz), SCNVector3(-hx, hy, hz),
            ]
            let edges: [UInt32] = [
                0, 1, 1, 2, 2, 3, 3, 0,
                4, 5, 5, 6, 6, 7, 7, 4,
                0, 4, 1, 5, 2, 6, 3, 7,
            ]
            let src = SCNGeometrySource(vertices: corners)
            let elem = SCNGeometryElement(indices: edges, primitiveType: .line)
            let geom = SCNGeometry(sources: [src], elements: [elem])
            let mat = SCNMaterial()
            mat.diffuse.contents = color
            mat.lightingModel = .constant
            geom.materials = [mat]
            return SCNNode(geometry: geom)
        }

        private func makeBillboardLabel(text: String, color: UIColor) -> SCNNode {
            let scale: CGFloat = 2.0
            let font = UIFont.monospacedSystemFont(ofSize: 13 * scale, weight: .bold)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: color,
            ]
            let textSize = (text as NSString).size(withAttributes: attrs)
            let padX: CGFloat = 8 * scale
            let padY: CGFloat = 4 * scale
            let imgSize = CGSize(width: ceil(textSize.width + padX * 2), height: ceil(textSize.height + padY * 2))

            let renderer = UIGraphicsImageRenderer(size: imgSize)
            let img = renderer.image { ctx in
                let rect = CGRect(origin: .zero, size: imgSize)
                let path = UIBezierPath(roundedRect: rect, cornerRadius: 7 * scale)
                UIColor(white: 0.05, alpha: 0.78).setFill()
                path.fill()
                color.withAlphaComponent(0.65).setStroke()
                path.lineWidth = 1.5 * scale
                path.stroke()
                (text as NSString).draw(at: CGPoint(x: padX, y: padY), withAttributes: attrs)
            }

            let aspect = imgSize.width / max(1, imgSize.height)
            let planeH: CGFloat = 0.13
            let plane = SCNPlane(width: planeH * aspect, height: planeH)
            let mat = SCNMaterial()
            mat.diffuse.contents = img
            mat.lightingModel = .constant
            mat.isDoubleSided = true
            mat.readsFromDepthBuffer = false
            plane.materials = [mat]

            let node = SCNNode(geometry: plane)
            let constraint = SCNBillboardConstraint()
            constraint.freeAxes = .all
            node.constraints = [constraint]
            node.renderingOrder = 50
            return node
        }

        private func makeFingerprint(
            room: RoomShellRecord,
            instances: [RoomObjectInstance],
            collisionMap: [String: InstanceCollisionReport],
            selectedInstanceId: String?,
            cutawayWalls: Bool
        ) -> String {
            var parts: [String] = [
                room.id,
                String(
                    format: "%.3f_%.3f_%.3f_%d_%d", room.widthMeters, room.depthMeters, room.heightMeters, room.footprintPolygon.count,
                    cutawayWalls ? 1 : 0),
                selectedInstanceId ?? "",
            ]
            for pt in room.footprintPolygon {
                parts.append(String(format: "%.2f,%.2f", pt.x, pt.z))
            }
            for op in room.openings {
                parts.append(
                    String(
                        format: "%@:%.2f,%.2f,%.2f,%.2f,%.2f,%.2f",
                        op.id, op.startX, op.startZ, op.endX, op.endZ, op.floorOffsetMeters, op.heightMeters
                    ))
            }
            for i in instances {
                let st = collisionMap[i.id]?.status.rawValue ?? "pass"
                parts.append(
                    String(
                        format: "%@:%.3f,%.3f,%.3f,%.3f,%.3f,%.3f,%.3f,%d,%@",
                        i.id, i.xMeters, i.yMeters, i.zMeters, i.yawRadians,
                        i.widthMeters, i.heightMeters, i.depthMeters,
                        i.swingOpenEnabled ? 1 : 0, st
                    ))
            }
            return parts.joined(separator: "|")
        }
    }
}
