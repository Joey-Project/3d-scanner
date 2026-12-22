import Foundation
import Metal
import simd

/// Controls how back-facing (self-occluded) edges of the 3D primitive are rendered.
public enum HiddenLineDisplayMode: String, Codable, CaseIterable, Sendable {
    case hidden
    case dashed
    case xray

    public var displayName: String {
        switch self {
        case .hidden: return "Visible Only"
        case .dashed: return "Dashed Back"
        case .xray: return "X-Ray"
        }
    }
}

/// Apple Measure-style 3D surface aim reticle placed at the live raycast hit point.
public struct SurfaceReticleState: Sendable, Equatable {
    public var worldPosition: SIMD3<Float>
    public var worldNormal: SIMD3<Float>
    public var isSnappedToPlane: Bool
    public var radiusMeters: Float

    public init(
        worldPosition: SIMD3<Float>,
        worldNormal: SIMD3<Float> = SIMD3<Float>(0, 1, 0),
        isSnappedToPlane: Bool = false,
        radiusMeters: Float = 0.045
    ) {
        self.worldPosition = worldPosition
        self.worldNormal = worldNormal
        self.isSnappedToPlane = isSnappedToPlane
        self.radiusMeters = radiusMeters
    }
}

/// GPU-ready colored 3D vertex for lines and live surface anchor points.
public struct OverlayColoredVertex: Sendable, Equatable {
    public var position: SIMD3<Float>
    public var color: SIMD4<Float>

    public init(position: SIMD3<Float>, color: SIMD4<Float>) {
        self.position = position
        self.color = color
    }
}

/// GPU-ready textured 3D vertex for AR Placement real-photo faces.
public struct OverlayTexturedVertex: Sendable, Equatable {
    public var position: SIMD3<Float>
    public var uv: SIMD2<Float>

    public init(position: SIMD3<Float>, uv: SIMD2<Float>) {
        self.position = position
        self.uv = uv
    }
}

public struct OverlayTexturedFaceBatch: @unchecked Sendable {
    public var vertices: [OverlayTexturedVertex]
    public var texture: MTLTexture
    public var alpha: Float

    public init(vertices: [OverlayTexturedVertex], texture: MTLTexture, alpha: Float) {
        self.vertices = vertices
        self.texture = texture
        self.alpha = alpha
    }
}

public enum ARPlacementDisplayStyle: String, Codable, CaseIterable, Sendable {
    case wireframe
    case translucentTextured
    case opaqueTextured

    public var displayName: String {
        switch self {
        case .wireframe: return "纯几何"
        case .translucentTextured: return "半透明贴图"
        case .opaqueTextured: return "不透明贴图"
        }
    }
}

public struct LiveOverlayGeometry: Sendable {
    /// Pairwise foreground line-segment vertices in world coordinates (depth-tested against real scanned surface).
    public var lineVertices: [OverlayColoredVertex]
    /// Pairwise background / x-ray / always-visible line segments (drawn without depth culling when Dashed/X-Ray active).
    public var overlayUnoccludedLineVertices: [OverlayColoredVertex]
    /// Optional surface anchor points in world coordinates (hidden by default to keep viewport clean).
    public var pointVertices: [OverlayColoredVertex]
    /// Real scanned LiDAR surface triangles written into the depth-only occlusion prepass (count is multiple of 3).
    public var occluderTriangleVertices: [SIMD3<Float>]
    /// Depth-tested textured 3D quads for AR Placement (translucent or opaque baked furniture faces).
    public var texturedFaceBatches: [OverlayTexturedFaceBatch]

    public init(
        lineVertices: [OverlayColoredVertex] = [],
        overlayUnoccludedLineVertices: [OverlayColoredVertex] = [],
        pointVertices: [OverlayColoredVertex] = [],
        occluderTriangleVertices: [SIMD3<Float>] = [],
        texturedFaceBatches: [OverlayTexturedFaceBatch] = []
    ) {
        self.lineVertices = lineVertices
        self.overlayUnoccludedLineVertices = overlayUnoccludedLineVertices
        self.pointVertices = pointVertices
        self.occluderTriangleVertices = occluderTriangleVertices
        self.texturedFaceBatches = texturedFaceBatches
    }
}

/// 3D doorway / window frame rendered directly in Full-Room Scan AR so users get unmistakable visual confirmation.
/// - When `heightObserved == true`, renders solid GREEN (lintel/sill verified from LiDAR or user confirmed).
/// - When `heightObserved == false`, renders top bar DASHED AMBER to guide the user to tilt up and scan the lintel!
public struct RoomOpeningFrame3D: Sendable, Equatable {
    public var kind: RoomOpeningKind
    public var startWorld: SIMD3<Float>
    public var endWorld: SIMD3<Float>
    public var heightMeters: Float
    public var heightObserved: Bool

    public init(
        kind: RoomOpeningKind,
        startWorld: SIMD3<Float>,
        endWorld: SIMD3<Float>,
        heightMeters: Float,
        heightObserved: Bool = true
    ) {
        self.kind = kind
        self.startWorld = startWorld
        self.endWorld = endWorld
        self.heightMeters = heightMeters
        self.heightObserved = heightObserved
    }
}

/// Live Full-Room AR wireframe shell preview (supports concave/orthogonal polygon walls + glowing 3D openings!).
public struct RoomShellOverlayPreview: Sendable, Equatable {
    public var centerXZ: SIMD2<Float>
    public var floorY: Float
    public var widthMeters: Float
    public var depthMeters: Float
    public var heightMeters: Float
    public var polygonWorldXZ: [SIMD2<Float>]
    public var openingsWorld: [RoomOpeningFrame3D]
    public var pendingOpeningPointsWorld: [SIMD3<Float>]
    public var openingPositionsWorld: [SIMD3<Float>]

    public init(
        centerXZ: SIMD2<Float>,
        floorY: Float,
        widthMeters: Float,
        depthMeters: Float,
        heightMeters: Float,
        polygonWorldXZ: [SIMD2<Float>] = [],
        openingsWorld: [RoomOpeningFrame3D] = [],
        pendingOpeningPointsWorld: [SIMD3<Float>] = [],
        openingPositionsWorld: [SIMD3<Float>] = []
    ) {
        self.centerXZ = centerXZ
        self.floorY = floorY
        self.widthMeters = widthMeters
        self.depthMeters = depthMeters
        self.heightMeters = heightMeters
        self.polygonWorldXZ = polygonWorldXZ
        self.openingsWorld = openingsWorld
        self.pendingOpeningPointsWorld = pendingOpeningPointsWorld
        self.openingPositionsWorld = openingPositionsWorld
    }
}

/// Dedicated AR Placement interactive ghost rendered in real scale at the reticle or anchored drop location.
public struct ARPlacementGhostState: @unchecked Sendable {
    /// Bottom-center of the placed furniture on the floor/table surface in AR world coordinates.
    public var baseCenterWorld: SIMD3<Float>
    public var widthMeters: Float
    public var heightMeters: Float
    public var depthMeters: Float
    public var widthStdMeters: Float
    public var depthStdMeters: Float
    public var yawRadians: Float
    public var pitchRadians: Float
    public var rollRadians: Float
    public var scaleFactor: Float
    public var isAnchored: Bool
    public var collisionStatus: FitDecisionStatus
    public var swingClearanceMeters: Float
    public var showSwingArc: Bool
    public var slotWidthMeters: Float?
    public var displayStyle: ARPlacementDisplayStyle
    public var faceTextures: [PrimitiveFace: MTLTexture]

    public init(
        baseCenterWorld: SIMD3<Float>,
        widthMeters: Float,
        heightMeters: Float,
        depthMeters: Float,
        widthStdMeters: Float = 0.01,
        depthStdMeters: Float = 0.01,
        yawRadians: Float = 0,
        pitchRadians: Float = 0,
        rollRadians: Float = 0,
        scaleFactor: Float = 1.0,
        isAnchored: Bool = false,
        collisionStatus: FitDecisionStatus = .pass,
        swingClearanceMeters: Float = 0,
        showSwingArc: Bool = false,
        slotWidthMeters: Float? = nil,
        displayStyle: ARPlacementDisplayStyle = .translucentTextured,
        faceTextures: [PrimitiveFace: MTLTexture] = [:]
    ) {
        self.baseCenterWorld = baseCenterWorld
        self.widthMeters = widthMeters
        self.heightMeters = heightMeters
        self.depthMeters = depthMeters
        self.widthStdMeters = widthStdMeters
        self.depthStdMeters = depthStdMeters
        self.yawRadians = yawRadians
        self.pitchRadians = pitchRadians
        self.rollRadians = rollRadians
        self.scaleFactor = scaleFactor
        self.isAnchored = isAnchored
        self.collisionStatus = collisionStatus
        self.swingClearanceMeters = swingClearanceMeters
        self.showSwingArc = showSwingArc
        self.slotWidthMeters = slotWidthMeters
        self.displayStyle = displayStyle
        self.faceTextures = faceTextures
    }
}

/// Builds live 3D geometric overlay lines from real growing LiDAR surface meshes + multi-shape fits:
/// - Real surface growth edges (crease + silhouette + clean contour lines directly on scanned doors/tables/cylinders)
/// - Hardware depth-tested occlusion via `occluderTriangleVertices`
/// - Multi-shape parametric wireframe: Planar (dynamic growing door/wall), Cylinder (36-seg rings + silhouette), Box, Freeform
/// - Apple Measure-style 3D surface reticle aligned to real plane normal
public enum PrimitiveOverlayGeometryBuilder {
    public static func build(
        primitive: PrimitiveBoxState?,
        fittedShape: FittedShapeState? = nil,
        cameraWorldPosition: SIMD3<Float>? = nil,
        hiddenLineMode: HiddenLineDisplayMode = .hidden,
        surfaceReticle: SurfaceReticleState? = nil,
        liveSurfaceEdgeVertices: [OverlayColoredVertex] = [],
        occluderTriangleVertices: [SIMD3<Float>] = [],
        sampledWorldPoints: [SIMD3<Float>] = [],
        showSampledPoints: Bool = false,
        showUncertaintyShell: Bool = true,
        virtualSlotWidthMeters: Double? = nil,
        virtualSlotDecision: FitDecisionStatus? = nil,
        gravityLevelRotation: simd_float4x4 = matrix_identity_float4x4,
        rulerEndpointsWorld: (SIMD3<Float>, SIMD3<Float>)? = nil,
        sideProfileFace: PrimitiveFace? = nil,
        translucentRelocalizeTint: Bool = false,
        surfaceOpticalKind: SurfaceOpticalKind = .standard,
        roomContextInstances: [RoomObjectInstance] = [],
        arSessionFromRoomTransform: Transform4DoF = Transform4DoF(),
        roomShellPreview: RoomShellOverlayPreview? = nil,
        arPlacementGhost: ARPlacementGhostState? = nil
    ) -> LiveOverlayGeometry {
        var lines: [OverlayColoredVertex] = []
        var unoccludedLines: [OverlayColoredVertex] = []
        var points: [OverlayColoredVertex] = []
        var texturedBatches: [OverlayTexturedFaceBatch] = []

        // 0. Real scanned surface edges (grows live directly onto doors, walls, cylinders, tables!)
        if !liveSurfaceEdgeVertices.isEmpty {
            lines.append(contentsOf: liveSurfaceEdgeVertices)
        }

        // 0a. S2 LOD 1 Same-Room Context Skeletons (already measured objects in the current room)
        if !roomContextInstances.isEmpty {
            appendRoomContextLOD1(
                instances: roomContextInstances,
                arFromRoom: arSessionFromRoomTransform,
                into: &lines
            )
        }

        // 0a2. Full-Room Scan Live Shell Wireframe
        if let shell = roomShellPreview {
            appendRoomShellWireframe(shell, into: &unoccludedLines, points: &points)
        }

        // 0a3. Live AR Placement Interactive Ghost (works independently of active scan selection!)
        if let ghost = arPlacementGhost {
            appendARPlacementGhost(
                ghost,
                cameraWorldPosition: cameraWorldPosition,
                showUncertaintyShell: showUncertaintyShell,
                into: &unoccludedLines,
                texturedBatches: &texturedBatches
            )
        }

        // 0b. Apple Measure-style 3D surface reticle ring + center cross + surface normal tick (always visible on top)
        if let reticle = surfaceReticle {
            appendSurfaceReticle(reticle, into: &unoccludedLines, points: &points)
        }

        // 1. Optional LiDAR debug points (OFF by default to keep camera view clean)
        if showSampledPoints && !sampledWorldPoints.isEmpty {
            let ptColor = SIMD4<Float>(0.35, 0.95, 1.0, 0.75)
            points.reserveCapacity(min(sampledWorldPoints.count, 384))
            let strideStep = max(1, sampledWorldPoints.count / 384)
            for idx in stride(from: 0, to: sampledWorldPoints.count, by: strideStep) {
                points.append(OverlayColoredVertex(position: sampledWorldPoints[idx], color: ptColor))
            }
        }

        // 1b. Live 3D ruler calibration baseline + graduation ticks (always crisp on top)
        if let (rA, rB) = rulerEndpointsWorld {
            let rulerCol = SIMD4<Float>(1.0, 0.92, 0.15, 1.0)
            appendSegment(rA, rB, color: rulerCol, into: &unoccludedLines)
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
                    appendSegment(
                        p - tickAxis * (tickHalf * scale), p + tickAxis * (tickHalf * scale), color: rulerCol, into: &unoccludedLines)
                }
            }
        }

        // 2. Multi-shape parametric overlay when a fitted shape is active!
        if let shape = fittedShape, shape.initialized {
            switch shape.detectedKind {
            case .planar:
                appendPlanarShape(
                    shape,
                    showUncertaintyShell: showUncertaintyShell,
                    translucentTint: translucentRelocalizeTint,
                    opticalKind: surfaceOpticalKind,
                    into: &unoccludedLines
                )
                if let slotW = virtualSlotWidthMeters, slotW > 0.05 {
                    let primBox = primitive ?? shape.boxState
                    appendVirtualSlotWalls(
                        center: SIMD3<Float>(Float(primBox.centerX), Float(primBox.centerY), Float(primBox.centerZ)),
                        yaw: Float(primBox.yawRadians),
                        gravityRot: gravityLevelRotation,
                        slotW: Float(slotW),
                        hy: Float(max(0.15, primBox.heightMeters * 0.5)),
                        hz: Float(max(0.15, primBox.depthMeters * 0.5)),
                        decision: virtualSlotDecision,
                        into: &unoccludedLines
                    )
                }
                return LiveOverlayGeometry(
                    lineVertices: lines,
                    overlayUnoccludedLineVertices: unoccludedLines,
                    pointVertices: points,
                    occluderTriangleVertices: occluderTriangleVertices
                )

            case .cylinder:
                appendCylinderShape(
                    shape,
                    cameraWorldPosition: cameraWorldPosition,
                    hiddenLineMode: hiddenLineMode,
                    showUncertaintyShell: showUncertaintyShell,
                    translucentTint: translucentRelocalizeTint,
                    depthTestedLines: &lines,
                    unoccludedLines: &unoccludedLines
                )
                if let slotW = virtualSlotWidthMeters, slotW > 0.05 {
                    appendVirtualSlotWalls(
                        center: SIMD3<Float>(Float(shape.centerX), Float(shape.centerY), Float(shape.centerZ)),
                        yaw: Float(shape.yawRadians),
                        gravityRot: gravityLevelRotation,
                        slotW: Float(slotW),
                        hy: Float(shape.cylinderHeightMeters * 0.5),
                        hz: Float(shape.cylinderRadiusMeters),
                        decision: virtualSlotDecision,
                        into: &unoccludedLines
                    )
                }
                return LiveOverlayGeometry(
                    lineVertices: lines,
                    overlayUnoccludedLineVertices: unoccludedLines,
                    pointVertices: points,
                    occluderTriangleVertices: occluderTriangleVertices
                )

            case .freeform:
                // Freeform preserves real scanned contours in `lines` and draws a clean subtle uncertainty outer envelope.
                if let prim = primitive, prim.initialized, showUncertaintyShell {
                    appendFreeformEnvelope(
                        prim: prim,
                        cameraWorldPosition: cameraWorldPosition,
                        hiddenLineMode: hiddenLineMode,
                        gravityRot: gravityLevelRotation,
                        into: &unoccludedLines
                    )
                }
                if let slotW = virtualSlotWidthMeters, slotW > 0.05 {
                    let primBox = primitive ?? shape.boxState
                    appendVirtualSlotWalls(
                        center: SIMD3<Float>(Float(primBox.centerX), Float(primBox.centerY), Float(primBox.centerZ)),
                        yaw: Float(primBox.yawRadians),
                        gravityRot: gravityLevelRotation,
                        slotW: Float(slotW),
                        hy: Float(max(0.15, primBox.heightMeters * 0.5)),
                        hz: Float(max(0.15, primBox.depthMeters * 0.5)),
                        decision: virtualSlotDecision,
                        into: &unoccludedLines
                    )
                }
                return LiveOverlayGeometry(
                    lineVertices: lines,
                    overlayUnoccludedLineVertices: unoccludedLines,
                    pointVertices: points,
                    occluderTriangleVertices: occluderTriangleVertices
                )

            case .box, .auto:
                break  // fall through to crisp 6-face Box renderer below
            }
        }

        guard let prim = primitive, prim.initialized else {
            return LiveOverlayGeometry(
                lineVertices: lines,
                overlayUnoccludedLineVertices: unoccludedLines,
                pointVertices: points,
                occluderTriangleVertices: occluderTriangleVertices,
                texturedFaceBatches: texturedBatches
            )
        }

        let center = SIMD3<Float>(Float(prim.centerX), Float(prim.centerY), Float(prim.centerZ))
        let yawQ = simd_quatf(angle: Float(prim.yawRadians), axis: SIMD3<Float>(0, 1, 0))
        let rot = simd_float4x4(yawQ) * gravityLevelRotation

        func toWorld(_ local: SIMD3<Float>) -> SIMD3<Float> {
            let r = rot * SIMD4<Float>(local.x, local.y, local.z, 1.0)
            return center + SIMD3<Float>(r.x, r.y, r.z)
        }
        func dirToWorld(_ localDir: SIMD3<Float>) -> SIMD3<Float> {
            let r = rot * SIMD4<Float>(localDir.x, localDir.y, localDir.z, 0.0)
            return simd_normalize(SIMD3<Float>(r.x, r.y, r.z))
        }

        let hx = Float(prim.widthMeters * 0.5)
        let hy = Float(prim.heightMeters * 0.5)
        let hz = Float(prim.depthMeters * 0.5)

        // Inner core box corners in local coords:
        // 0:(-,-,-) 1:(+,-,-) 2:(+,+,-) 3:(-,+,-) 4:(-,-,+) 5:(+,-,+) 6:(+,+,+) 7:(-,+,+)
        let c: [SIMD3<Float>] = [
            SIMD3(-hx, -hy, -hz), SIMD3(hx, -hy, -hz),
            SIMD3(hx, hy, -hz), SIMD3(-hx, hy, -hz),
            SIMD3(-hx, -hy, hz), SIMD3(hx, -hy, hz),
            SIMD3(hx, hy, hz), SIMD3(-hx, hy, hz),
        ].map(toWorld)

        let faceQuads: [(PrimitiveFace, [Int], SIMD3<Float>, SIMD3<Float>)] = [
            (.rightPosX, [1, 5, 6, 2], SIMD3(1, 0, 0), SIMD3(hx, 0, 0)),
            (.leftNegX, [4, 0, 3, 7], SIMD3(-1, 0, 0), SIMD3(-hx, 0, 0)),
            (.topPosY, [3, 2, 6, 7], SIMD3(0, 1, 0), SIMD3(0, hy, 0)),
            (.bottomNegY, [4, 5, 1, 0], SIMD3(0, -1, 0), SIMD3(0, -hy, 0)),
            (.frontPosZ, [4, 5, 6, 7], SIMD3(0, 0, 1), SIMD3(0, 0, hz)),
            (.backNegZ, [0, 1, 2, 3], SIMD3(0, 0, -1), SIMD3(0, 0, -hz)),
        ]

        // Analytical convex-box front-face visibility test from current camera world position.
        var faceVisible: [PrimitiveFace: Bool] = [:]
        if let camPos = cameraWorldPosition {
            for (faceKey, _, localN, localCenter) in faceQuads {
                let nW = dirToWorld(localN)
                let fcW = toWorld(localCenter)
                faceVisible[faceKey] = simd_dot(nW, camPos - fcW) > 0.0
            }
        } else {
            for (faceKey, _, _, _) in faceQuads {
                faceVisible[faceKey] = true
            }
        }

        let faceByKey = Dictionary(uniqueKeysWithValues: prim.faces.map { ($0.face, $0) })

        // 12 unique box edges with their 2 adjacent faces: eliminates double-drawing and enables crisp hidden-line culling!
        let uniqueEdges: [(Int, Int, PrimitiveFace, PrimitiveFace)] = [
            (0, 1, .backNegZ, .bottomNegY),
            (1, 2, .backNegZ, .rightPosX),
            (2, 3, .backNegZ, .topPosY),
            (3, 0, .backNegZ, .leftNegX),
            (4, 5, .frontPosZ, .bottomNegY),
            (5, 6, .frontPosZ, .rightPosX),
            (6, 7, .frontPosZ, .topPosY),
            (7, 4, .frontPosZ, .leftNegX),
            (0, 4, .leftNegX, .bottomNegY),
            (1, 5, .rightPosX, .bottomNegY),
            (2, 6, .rightPosX, .topPosY),
            (3, 7, .leftNegX, .topPosY),
        ]

        for (iA, iB, fA, fB) in uniqueEdges {
            let visA = faceVisible[fA] ?? true
            let visB = faceVisible[fB] ?? true
            let edgeVisible = visA || visB

            let chosenFace: PrimitiveFace
            if visA && !visB {
                chosenFace = fA
            } else if visB && !visA {
                chosenFace = fB
            } else {
                // Both visible (or both hidden): prefer observed/userMeasured over inferred.
                let sA = faceByKey[fA]?.observability
                chosenFace = (sA == .observed || sA == .userMeasured) ? fA : fB
            }

            var color = colorForFace(faceByKey[chosenFace])
            if translucentRelocalizeTint {
                color = SIMD4<Float>(0.35, 0.82, 1.0, 0.70)
            }

            if edgeVisible {
                appendSegment(c[iA], c[iB], color: color, into: &lines)
            } else {
                switch hiddenLineMode {
                case .hidden:
                    break
                case .dashed:
                    let backCol = SIMD4<Float>(color.x, color.y, color.z, 0.42)
                    // Route dashed rear box edges through unoccludedLines so foreground LiDAR mesh depth doesn't hide them!
                    appendDashedSegment(c[iA], c[iB], color: backCol, dashCount: 7, into: &unoccludedLines)
                case .xray:
                    let backCol = SIMD4<Float>(color.x, color.y, color.z, 0.32)
                    appendSegment(c[iA], c[iB], color: backCol, into: &unoccludedLines)
                }
            }
        }

        // Face-level overlays: side-profile magenta guide + cross-hatching for unverified faces (respecting occlusion)
        for (faceKey, q, _, _) in faceQuads {
            let isVis = faceVisible[faceKey] ?? true
            let state = faceByKey[faceKey]
            let p0 = c[q[0]], p1 = c[q[1]], p2 = c[q[2]], p3 = c[q[3]]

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

            if let obs = state?.observability, obs != .observed && obs != .userMeasured {
                let shouldHatch = isVis || hiddenLineMode != .hidden
                if shouldHatch {
                    let baseCol = colorForFace(state)
                    let alpha: Float = isVis ? 0.50 : 0.20
                    let hatchColor = SIMD4<Float>(baseCol.x, baseCol.y, baseCol.z, alpha)
                    if isVis || hiddenLineMode == .xray {
                        appendSegment(p0, p2, color: hatchColor, into: &lines)
                        appendSegment(p1, p3, color: hatchColor, into: &lines)
                    } else {
                        appendDashedSegment(p0, p2, color: hatchColor, dashCount: 6, into: &lines)
                        appendDashedSegment(p1, p3, color: hatchColor, dashCount: 6, into: &lines)
                    }
                }
            }
        }

        // 2. +/- 2-sigma Outer Uncertainty Shell (also backface-culled so only clean outer visible edges show)
        if showUncertaintyShell {
            let padX = min(0.10, Float(prim.widthStdMeters * 2.0))
            let padY = min(0.10, Float(prim.heightStdMeters * 2.0))
            let padZ = min(0.10, Float(prim.depthStdMeters * 2.0))
            let ox = hx + padX
            let oy = hy + padY
            let oz = hz + padZ
            let o: [SIMD3<Float>] = [
                SIMD3(-ox, -oy, -oz), SIMD3(ox, -oy, -oz),
                SIMD3(ox, oy, -oz), SIMD3(-ox, oy, -oz),
                SIMD3(-ox, -oy, oz), SIMD3(ox, -oy, oz),
                SIMD3(ox, oy, oz), SIMD3(-ox, oy, oz),
            ].map(toWorld)
            let shellColor = SIMD4<Float>(0.25, 0.85, 1.0, 0.35)
            for (iA, iB, fA, fB) in uniqueEdges {
                let edgeVis = (faceVisible[fA] ?? true) || (faceVisible[fB] ?? true)
                if edgeVis || hiddenLineMode == .xray {
                    appendDashedSegment(o[iA], o[iB], color: shellColor, dashCount: 5, into: &lines)
                }
            }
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

        return LiveOverlayGeometry(
            lineVertices: lines,
            overlayUnoccludedLineVertices: unoccludedLines,
            pointVertices: points,
            occluderTriangleVertices: occluderTriangleVertices,
            texturedFaceBatches: texturedBatches
        )
    }

    // MARK: - S2 LOD 1 Room Context Skeletons

    private static func appendRoomContextLOD1(
        instances: [RoomObjectInstance],
        arFromRoom: Transform4DoF,
        into out: inout [OverlayColoredVertex]
    ) {
        for item in instances where item.focusLOD != .lod2Background {
            let hx = item.widthMeters * 0.5
            let hy = item.heightMeters * 0.5
            let hz = max(0.015, item.depthMeters * 0.5)
            let localCorners: [SIMD3<Double>] = [
                SIMD3(-hx, -hy, -hz), SIMD3(hx, -hy, -hz), SIMD3(hx, hy, -hz), SIMD3(-hx, hy, -hz),
                SIMD3(-hx, -hy, hz), SIMD3(hx, -hy, hz), SIMD3(hx, hy, hz), SIMD3(-hx, hy, hz),
            ]
            let c = cos(item.yawRadians)
            let s = sin(item.yawRadians)
            let itemCenter = SIMD3<Double>(item.xMeters, item.yMeters + hy, item.zMeters)
            let arCorners: [SIMD3<Float>] = localCorners.map { p in
                let roomP = SIMD3<Double>(
                    c * p.x + s * p.z + itemCenter.x,
                    p.y + itemCenter.y,
                    -s * p.x + c * p.z + itemCenter.z
                )
                let arP = arFromRoom.apply(to: roomP)
                return SIMD3<Float>(Float(arP.x), Float(arP.y), Float(arP.z))
            }

            let col: SIMD4<Float>
            if item.surfaceOpticalKind == .mirror || item.surfaceOpticalKind == .glassWindow {
                col = SIMD4<Float>(0.45, 0.94, 1.0, 0.78)
            } else {
                switch item.rigidity {
                case .static:
                    col = SIMD4<Float>(0.32, 0.80, 0.96, 0.62)
                case .articulated:
                    col = SIMD4<Float>(1.0, 0.72, 0.25, 0.68)
                case .soft:
                    col = SIMD4<Float>(0.85, 0.55, 1.0, 0.58)
                }
            }

            let edges: [(Int, Int)] = [
                (0, 1), (1, 2), (2, 3), (3, 0),
                (4, 5), (5, 6), (6, 7), (7, 4),
                (0, 4), (1, 5), (2, 6), (3, 7),
            ]
            for (a, b) in edges {
                appendDashedSegment(arCorners[a], arCorners[b], color: col, dashCount: 6, into: &out)
            }
        }
    }

    // MARK: - Full-Room Scan Live Shell & AR Placement Ghost

    private static func appendRoomShellWireframe(
        _ shell: RoomShellOverlayPreview,
        into out: inout [OverlayColoredVertex],
        points: inout [OverlayColoredVertex]
    ) {
        let y0 = shell.floorY + 0.006
        let y1 = shell.floorY + shell.heightMeters

        // Use actual concave/orthogonal polygon walls when available; fall back to rectangle only before enough walls exist
        let polyXZ: [SIMD2<Float>]
        if shell.polygonWorldXZ.count >= 3 {
            polyXZ = shell.polygonWorldXZ
        } else {
            let hw = shell.widthMeters * 0.5
            let hd = shell.depthMeters * 0.5
            let cx = shell.centerXZ.x
            let cz = shell.centerXZ.y
            polyXZ = [
                SIMD2(cx - hw, cz - hd),
                SIMD2(cx + hw, cz - hd),
                SIMD2(cx + hw, cz + hd),
                SIMD2(cx - hw, cz + hd),
            ]
        }

        let floorPts = polyXZ.map { SIMD3<Float>($0.x, y0, $0.y) }
        let ceilPts = polyXZ.map { SIMD3<Float>($0.x, y1, $0.y) }

        let floorCol = SIMD4<Float>(0.20, 0.96, 0.65, 0.95)
        let wallCol = SIMD4<Float>(0.30, 0.85, 1.0, 0.72)
        let n = floorPts.count
        for i in 0..<n {
            let next = (i + 1) % n
            appendSegment(floorPts[i], floorPts[next], color: floorCol, into: &out)
            appendDashedSegment(ceilPts[i], ceilPts[next], color: wallCol, dashCount: 8, into: &out)
            appendSegment(floorPts[i], ceilPts[i], color: wallCol, into: &out)
        }

        // Glowing 3D rectangular frames for confirmed openings:
        // - heightObserved == true -> SOLID GREEN (doorway) / SOLID CYAN (window)
        // - heightObserved == false -> DASHED AMBER top bar signaling "tilt up to scan lintel!"
        for op in shell.openingsWorld {
            let col: SIMD4<Float>
            if op.heightObserved {
                col = op.kind == .doorway ? SIMD4<Float>(0.18, 0.96, 0.48, 1.0) : SIMD4<Float>(0.25, 0.90, 1.0, 1.0)
            } else {
                col = SIMD4<Float>(1.0, 0.72, 0.12, 1.0)
            }
            let b0 = op.startWorld
            let b1 = op.endWorld
            let t0 = b0 + SIMD3<Float>(0, op.heightMeters, 0)
            let t1 = b1 + SIMD3<Float>(0, op.heightMeters, 0)
            appendSegment(b0, b1, color: col, into: &out)
            if op.heightObserved {
                appendSegment(b0, t0, color: col, into: &out)
                appendSegment(b1, t1, color: col, into: &out)
                appendSegment(t0, t1, color: col, into: &out)
            } else {
                appendSegment(b0, b0 + SIMD3<Float>(0, min(op.heightMeters, 1.35), 0), color: col, into: &out)
                appendSegment(b1, b1 + SIMD3<Float>(0, min(op.heightMeters, 1.35), 0), color: col, into: &out)
                appendDashedSegment(b0 + SIMD3<Float>(0, min(op.heightMeters, 1.35), 0), t0, color: col, dashCount: 6, into: &out)
                appendDashedSegment(b1 + SIMD3<Float>(0, min(op.heightMeters, 1.35), 0), t1, color: col, dashCount: 6, into: &out)
                appendDashedSegment(t0, t1, color: col, dashCount: 8, into: &out)
            }
            let diagCol = SIMD4<Float>(col.x, col.y, col.z, 0.42)
            appendDashedSegment(b0, t1, color: diagCol, dashCount: 8, into: &out)
            appendDashedSegment(b1, t0, color: diagCol, dashCount: 8, into: &out)
        }

        // Pending opening pick corners (bright yellow beacons while marking point 1/2/3)
        let pendCol = SIMD4<Float>(1.0, 0.96, 0.20, 1.0)
        for (idx, p) in shell.pendingOpeningPointsWorld.enumerated() {
            appendSegment(p - SIMD3(0, 0.18, 0), p + SIMD3(0, 0.18, 0), color: pendCol, into: &out)
            points.append(OverlayColoredVertex(position: p, color: pendCol))
            if idx > 0 {
                appendDashedSegment(shell.pendingOpeningPointsWorld[idx - 1], p, color: pendCol, dashCount: 8, into: &out)
            }
        }

        // Legacy single-point opening beacons (if any)
        let openCol = SIMD4<Float>(1.0, 0.78, 0.15, 0.98)
        for p in shell.openingPositionsWorld {
            appendSegment(p - SIMD3(0, 0.25, 0), p + SIMD3(0, 0.25, 0), color: openCol, into: &out)
            points.append(OverlayColoredVertex(position: p, color: openCol))
        }
    }

    private static func appendARPlacementGhost(
        _ ghost: ARPlacementGhostState,
        cameraWorldPosition: SIMD3<Float>?,
        showUncertaintyShell: Bool,
        into out: inout [OverlayColoredVertex],
        texturedBatches: inout [OverlayTexturedFaceBatch]
    ) {
        let qYaw = simd_quatf(angle: ghost.yawRadians, axis: SIMD3<Float>(0, 1, 0))
        let qPitch = simd_quatf(angle: ghost.pitchRadians, axis: SIMD3<Float>(1, 0, 0))
        let qRoll = simd_quatf(angle: ghost.rollRadians, axis: SIMD3<Float>(0, 0, 1))
        let rot = qYaw * qPitch * qRoll
        let axX = rot.act(SIMD3<Float>(1, 0, 0))
        let axY = rot.act(SIMD3<Float>(0, 1, 0))
        let axZ = rot.act(SIMD3<Float>(0, 0, 1))

        let sc = max(0.25, min(3.0, ghost.scaleFactor))
        let hw = max(0.03, ghost.widthMeters * 0.5 * sc)
        let hh = max(0.03, ghost.heightMeters * sc)
        let hd = max(0.03, ghost.depthMeters * 0.5 * sc)
        let base = ghost.baseCenterWorld + SIMD3<Float>(0, 0.004, 0)

        func pt(_ lx: Float, _ ly: Float, _ lz: Float) -> SIMD3<Float> {
            base + axX * lx + axY * ly + axZ * lz
        }

        let mainCol: SIMD4<Float>
        switch ghost.collisionStatus {
        case .pass:
            mainCol = ghost.isAnchored ? SIMD4<Float>(0.15, 0.98, 0.50, 1.0) : SIMD4<Float>(0.25, 0.92, 1.0, 0.95)
        case .marginalNeedsRemeasure:
            mainCol = SIMD4<Float>(1.0, 0.78, 0.15, 1.0)
        case .fail:
            mainCol = SIMD4<Float>(1.0, 0.25, 0.25, 1.0)
        case .blockedByUnknown:
            mainCol = SIMD4<Float>(0.78, 0.42, 1.0, 1.0)
        }

        // Textured 3D faces when translucent or opaque style is active and textures exist
        if ghost.displayStyle != .wireframe && !ghost.faceTextures.isEmpty {
            let alpha: Float = (ghost.displayStyle == .opaqueTextured) ? 1.0 : 0.74
            // Face quads matching SCNBox UV orientation: TL(0,0), TR(1,0), BR(1,1), BL(0,1)
            let faceQuads:
                [(face: PrimitiveFace, center: SIMD3<Float>, tl: SIMD3<Float>, tr: SIMD3<Float>, br: SIMD3<Float>, bl: SIMD3<Float>)] = [
                    (.frontPosZ, pt(0, hh * 0.5, hd), pt(-hw, hh, hd), pt(hw, hh, hd), pt(hw, 0, hd), pt(-hw, 0, hd)),
                    (.backNegZ, pt(0, hh * 0.5, -hd), pt(hw, hh, -hd), pt(-hw, hh, -hd), pt(-hw, 0, -hd), pt(hw, 0, -hd)),
                    (.rightPosX, pt(hw, hh * 0.5, 0), pt(hw, hh, hd), pt(hw, hh, -hd), pt(hw, 0, -hd), pt(hw, 0, hd)),
                    (.leftNegX, pt(-hw, hh * 0.5, 0), pt(-hw, hh, -hd), pt(-hw, hh, hd), pt(-hw, 0, hd), pt(-hw, 0, -hd)),
                    (.topPosY, pt(0, hh, 0), pt(-hw, hh, -hd), pt(hw, hh, -hd), pt(hw, hh, hd), pt(-hw, hh, hd)),
                    (.bottomNegY, pt(0, 0, 0), pt(-hw, 0, hd), pt(hw, 0, hd), pt(hw, 0, -hd), pt(-hw, 0, -hd)),
                ]
            // Sort back-to-front relative to camera for clean alpha blending in translucent mode
            let sortedQuads:
                [(face: PrimitiveFace, center: SIMD3<Float>, tl: SIMD3<Float>, tr: SIMD3<Float>, br: SIMD3<Float>, bl: SIMD3<Float>)]
            if let cam = cameraWorldPosition {
                sortedQuads = faceQuads.sorted { simd_distance_squared($0.center, cam) > simd_distance_squared($1.center, cam) }
            } else {
                sortedQuads = faceQuads
            }

            for q in sortedQuads {
                guard let tex = ghost.faceTextures[q.face] else { continue }
                let verts: [OverlayTexturedVertex] = [
                    OverlayTexturedVertex(position: q.tl, uv: SIMD2(0, 0)),
                    OverlayTexturedVertex(position: q.bl, uv: SIMD2(0, 1)),
                    OverlayTexturedVertex(position: q.tr, uv: SIMD2(1, 0)),
                    OverlayTexturedVertex(position: q.tr, uv: SIMD2(1, 0)),
                    OverlayTexturedVertex(position: q.bl, uv: SIMD2(0, 1)),
                    OverlayTexturedVertex(position: q.br, uv: SIMD2(1, 1)),
                ]
                texturedBatches.append(OverlayTexturedFaceBatch(vertices: verts, texture: tex, alpha: alpha))
            }
        }

        let corners: [SIMD3<Float>] = [
            pt(-hw, 0, -hd), pt(hw, 0, -hd), pt(hw, 0, hd), pt(-hw, 0, hd),
            pt(-hw, hh, -hd), pt(hw, hh, -hd), pt(hw, hh, hd), pt(-hw, hh, hd),
        ]
        // Show full collision wireframe border in Pure Geometry & Translucent modes (and base perimeter in Opaque mode)
        if ghost.displayStyle != .opaqueTextured || ghost.faceTextures.isEmpty {
            let edges: [(Int, Int)] = [
                (0, 1), (1, 2), (2, 3), (3, 0),
                (4, 5), (5, 6), (6, 7), (7, 4),
                (0, 4), (1, 5), (2, 6), (3, 7),
            ]
            for (a, b) in edges {
                appendSegment(corners[a], corners[b], color: mainCol, into: &out)
            }
        } else {
            // In opaque mode, draw crisp base floor collision border only
            for i in 0..<4 {
                appendSegment(corners[i], corners[(i + 1) % 4], color: mainCol, into: &out)
            }
        }

        // Front (+Z) chevron arrow on floor so user immediately knows which side faces forward!
        let arrowCol = SIMD4<Float>(1.0, 0.95, 0.30, 0.95)
        appendSegment(pt(-hw * 0.3, 0.01, hd), pt(0, 0.01, hd + 0.14), color: arrowCol, into: &out)
        appendSegment(pt(hw * 0.3, 0.01, hd), pt(0, 0.01, hd + 0.14), color: arrowCol, into: &out)

        // Optional ±2σ outer uncertainty footprint on floor
        if showUncertaintyShell {
            let ow = hw + min(0.08, ghost.widthStdMeters * 2.0)
            let od = hd + min(0.08, ghost.depthStdMeters * 2.0)
            let shellCol = SIMD4<Float>(mainCol.x, mainCol.y, mainCol.z, 0.55)
            let sc = [pt(-ow, 0.006, -od), pt(ow, 0.006, -od), pt(ow, 0.006, od), pt(-ow, 0.006, od)]
            for i in 0..<4 {
                appendDashedSegment(sc[i], sc[(i + 1) % 4], color: shellCol, dashCount: 8, into: &out)
            }
        }

        // Optional articulated door / drawer swing sweep on floor (+Z)
        if ghost.showSwingArc && ghost.swingClearanceMeters > 0.04 {
            let sw = ghost.swingClearanceMeters
            let swingCol = SIMD4<Float>(1.0, 0.65, 0.15, 0.90)
            let s0 = pt(-hw, 0.01, hd)
            let s1 = pt(hw, 0.01, hd)
            let s2 = pt(hw, 0.01, hd + sw)
            let s3 = pt(-hw, 0.01, hd + sw)
            appendDashedSegment(s0, s3, color: swingCol, dashCount: 6, into: &out)
            appendDashedSegment(s1, s2, color: swingCol, dashCount: 6, into: &out)
            appendDashedSegment(s3, s2, color: swingCol, dashCount: 8, into: &out)
        }

        // Optional virtual slot boundary walls flanking left & right
        if let slotW = ghost.slotWidthMeters, slotW > 0.05 {
            let sx = slotW * 0.5
            let wallH = hh + 0.12
            let wallD = hd + 0.10
            let slotCol = SIMD4<Float>(mainCol.x, mainCol.y, mainCol.z, 0.78)
            for sign in [Float(-1.0), Float(1.0)] {
                let x = sign * sx
                let w0 = pt(x, 0, -wallD)
                let w1 = pt(x, 0, wallD)
                let w2 = pt(x, wallH, wallD)
                let w3 = pt(x, wallH, -wallD)
                appendDashedSegment(w0, w1, color: slotCol, dashCount: 6, into: &out)
                appendDashedSegment(w1, w2, color: slotCol, dashCount: 6, into: &out)
                appendDashedSegment(w2, w3, color: slotCol, dashCount: 6, into: &out)
                appendDashedSegment(w3, w0, color: slotCol, dashCount: 6, into: &out)
            }
        }
    }

    // MARK: - Planar / Cylinder / Freeform Parametric Wireframe Builders

    private static func appendPlanarShape(
        _ shape: FittedShapeState,
        showUncertaintyShell: Bool,
        translucentTint: Bool,
        opticalKind: SurfaceOpticalKind = .standard,
        into out: inout [OverlayColoredVertex]
    ) {
        let c = SIMD3<Float>(Float(shape.centerX), Float(shape.centerY), Float(shape.centerZ))
        let u = shape.planeAxisUWorld
        let v = shape.planeAxisVWorld
        let n = shape.planeNormalWorld
        let lift = n * 0.004

        let hw = Float(shape.planeWidthMeters * 0.5)
        let hh = Float(shape.planeHeightMeters * 0.5)
        let p0 = c - u * hw - v * hh + lift
        let p1 = c + u * hw - v * hh + lift
        let p2 = c + u * hw + v * hh + lift
        let p3 = c - u * hw + v * hh + lift

        let col: SIMD4<Float>
        if translucentTint {
            col = SIMD4<Float>(0.35, 0.82, 1.0, 0.75)
        } else if opticalKind == .mirror {
            col = SIMD4<Float>(0.42, 0.95, 1.0, 1.0)
        } else if opticalKind == .glassWindow {
            col = SIMD4<Float>(0.32, 0.78, 1.0, 1.0)
        } else if opticalKind == .glossyMetal {
            col = SIMD4<Float>(0.98, 0.86, 0.35, 1.0)
        } else {
            col = SIMD4<Float>(0.15, 0.98, 0.55, 1.0)
        }
        appendSegment(p0, p1, color: col, into: &out)
        appendSegment(p1, p2, color: col, into: &out)
        appendSegment(p2, p3, color: col, into: &out)
        appendSegment(p3, p0, color: col, into: &out)

        // Specular / glass diagonal reflection strokes so mirrors & windows are unmistakable in AR!
        if opticalKind == .mirror || opticalKind == .glassWindow {
            let sheenCol = SIMD4<Float>(0.65, 0.96, 1.0, 0.80)
            let offsets: [Float] = [-0.45, 0.0, 0.45]
            for off in offsets {
                let s0 = c + u * (off * hw - 0.25 * hw) + v * (-0.25 * hh) + lift
                let s1 = c + u * (off * hw + 0.25 * hw) + v * (0.25 * hh) + lift
                appendSegment(s0, s1, color: sheenCol, into: &out)
            }
        }

        // Subtle center axis ticks showing live W x H orientation on doors / walls / tabletops.
        let tickCol = SIMD4<Float>(0.35, 0.95, 1.0, 0.70)
        appendDashedSegment(c - u * hw + lift, c + u * hw + lift, color: tickCol, dashCount: 8, into: &out)
        appendDashedSegment(c - v * hh + lift, c + v * hh + lift, color: tickCol, dashCount: 8, into: &out)

        if showUncertaintyShell {
            let ow = hw + min(0.08, Float(shape.planeWidthStdMeters * 2.0))
            let oh = hh + min(0.08, Float(shape.planeHeightStdMeters * 2.0))
            let q0 = c - u * ow - v * oh + lift
            let q1 = c + u * ow - v * oh + lift
            let q2 = c + u * ow + v * oh + lift
            let q3 = c - u * ow + v * oh + lift
            let shellCol = SIMD4<Float>(0.25, 0.85, 1.0, 0.40)
            appendDashedSegment(q0, q1, color: shellCol, dashCount: 8, into: &out)
            appendDashedSegment(q1, q2, color: shellCol, dashCount: 8, into: &out)
            appendDashedSegment(q2, q3, color: shellCol, dashCount: 8, into: &out)
            appendDashedSegment(q3, q0, color: shellCol, dashCount: 8, into: &out)
        }
    }

    private static func appendCylinderShape(
        _ shape: FittedShapeState,
        cameraWorldPosition: SIMD3<Float>?,
        hiddenLineMode: HiddenLineDisplayMode,
        showUncertaintyShell: Bool,
        translucentTint: Bool,
        depthTestedLines: inout [OverlayColoredVertex],
        unoccludedLines: inout [OverlayColoredVertex]
    ) {
        let c = SIMD3<Float>(Float(shape.centerX), Float(shape.centerY), Float(shape.centerZ))
        let r = max(0.015, Float(shape.cylinderRadiusMeters))
        let hh = max(0.015, Float(shape.cylinderHeightMeters * 0.5))
        let topC = c + SIMD3<Float>(0, hh, 0)
        let botC = c - SIMD3<Float>(0, hh, 0)

        let col = translucentTint ? SIMD4<Float>(0.35, 0.82, 1.0, 0.75) : SIMD4<Float>(0.15, 0.98, 0.55, 1.0)
        let backCol = SIMD4<Float>(col.x, col.y, col.z, hiddenLineMode == .dashed ? 0.38 : 0.28)
        let segments = 36

        let camXZ: SIMD2<Float>
        let camY: Float
        if let cam = cameraWorldPosition {
            camXZ = SIMD2<Float>(cam.x - c.x, cam.z - c.z)
            camY = cam.y
        } else {
            camXZ = SIMD2<Float>(0, 1)
            camY = c.y + 0.3
        }
        let camHorizLen = max(1e-4, simd_length(camXZ))
        let camDirXZ = camXZ / camHorizLen
        let topVisible = camY >= topC.y - 0.02
        let botVisible = camY <= botC.y + 0.02

        for i in 0..<segments {
            let a0 = (Float(i) / Float(segments)) * 2.0 * Float.pi
            let a1 = (Float(i + 1) / Float(segments)) * 2.0 * Float.pi
            let midA = 0.5 * (a0 + a1)
            let midNormXZ = SIMD2<Float>(cos(midA), sin(midA))
            let arcFrontFacing = simd_dot(midNormXZ, camDirXZ) >= -0.08

            let off0 = SIMD3<Float>(cos(a0) * r, 0, sin(a0) * r)
            let off1 = SIMD3<Float>(cos(a1) * r, 0, sin(a1) * r)

            // Top ring: always visible if viewing from above, otherwise only front half is visible.
            if topVisible || arcFrontFacing {
                appendSegment(topC + off0, topC + off1, color: col, into: &unoccludedLines)
            } else if hiddenLineMode == .dashed && (i % 2 == 0) {
                appendSegment(topC + off0, topC + off1, color: backCol, into: &unoccludedLines)
            } else if hiddenLineMode == .xray {
                appendSegment(topC + off0, topC + off1, color: backCol, into: &unoccludedLines)
            }

            // Bottom ring: front half visible; back half occluded by cylinder body unless dashed/xray.
            if botVisible || arcFrontFacing {
                appendSegment(botC + off0, botC + off1, color: col, into: &unoccludedLines)
            } else if hiddenLineMode == .dashed && (i % 2 == 0) {
                appendSegment(botC + off0, botC + off1, color: backCol, into: &unoccludedLines)
            } else if hiddenLineMode == .xray {
                appendSegment(botC + off0, botC + off1, color: backCol, into: &unoccludedLines)
            }
        }

        // Exact left & right silhouette vertical generators perpendicular to camera horizontal ray!
        let silRight = SIMD3<Float>(-camDirXZ.y * r, 0, camDirXZ.x * r)
        appendSegment(botC + silRight, topC + silRight, color: col, into: &unoccludedLines)
        appendSegment(botC - silRight, topC - silRight, color: col, into: &unoccludedLines)

        // Front center meridian rib for strong 3D cylindrical curvature cue
        let frontRib = SIMD3<Float>(camDirXZ.x * r, 0, camDirXZ.y * r)
        appendDashedSegment(
            botC + frontRib, topC + frontRib, color: SIMD4<Float>(col.x, col.y, col.z, 0.55), dashCount: 6, into: &depthTestedLines)

        if showUncertaintyShell {
            let orad = r + min(0.06, Float(shape.cylinderRadiusStdMeters * 2.0))
            let shellCol = SIMD4<Float>(0.25, 0.85, 1.0, 0.35)
            for i in stride(from: 0, to: segments, by: 2) {
                let a0 = (Float(i) / Float(segments)) * 2.0 * Float.pi
                let a1 = (Float(i + 1) / Float(segments)) * 2.0 * Float.pi
                let off0 = SIMD3<Float>(cos(a0) * orad, 0, sin(a0) * orad)
                let off1 = SIMD3<Float>(cos(a1) * orad, 0, sin(a1) * orad)
                appendSegment(topC + off0, topC + off1, color: shellCol, into: &unoccludedLines)
                appendSegment(botC + off0, botC + off1, color: shellCol, into: &unoccludedLines)
            }
        }
    }

    private static func appendFreeformEnvelope(
        prim: PrimitiveBoxState,
        cameraWorldPosition: SIMD3<Float>?,
        hiddenLineMode: HiddenLineDisplayMode,
        gravityRot: simd_float4x4,
        into out: inout [OverlayColoredVertex]
    ) {
        let center = SIMD3<Float>(Float(prim.centerX), Float(prim.centerY), Float(prim.centerZ))
        let yawQ = simd_quatf(angle: Float(prim.yawRadians), axis: SIMD3<Float>(0, 1, 0))
        let rot = simd_float4x4(yawQ) * gravityRot
        func toWorld(_ local: SIMD3<Float>) -> SIMD3<Float> {
            let r = rot * SIMD4<Float>(local.x, local.y, local.z, 1.0)
            return center + SIMD3<Float>(r.x, r.y, r.z)
        }
        let hx = Float(prim.widthMeters * 0.5), hy = Float(prim.heightMeters * 0.5), hz = Float(prim.depthMeters * 0.5)
        let c: [SIMD3<Float>] = [
            SIMD3(-hx, -hy, -hz), SIMD3(hx, -hy, -hz), SIMD3(hx, hy, -hz), SIMD3(-hx, hy, -hz),
            SIMD3(-hx, -hy, hz), SIMD3(hx, -hy, hz), SIMD3(hx, hy, hz), SIMD3(-hx, hy, hz),
        ].map(toWorld)
        let col = SIMD4<Float>(0.35, 0.90, 1.0, 0.48)
        let edges: [(Int, Int)] = [
            (0, 1), (1, 2), (2, 3), (3, 0),
            (4, 5), (5, 6), (6, 7), (7, 4),
            (0, 4), (1, 5), (2, 6), (3, 7),
        ]
        _ = (cameraWorldPosition, hiddenLineMode)
        for (a, b) in edges {
            appendDashedSegment(c[a], c[b], color: col, dashCount: 6, into: &out)
        }
    }

    private static func appendVirtualSlotWalls(
        center: SIMD3<Float>,
        yaw: Float,
        gravityRot: simd_float4x4,
        slotW: Float,
        hy: Float,
        hz: Float,
        decision: FitDecisionStatus?,
        into out: inout [OverlayColoredVertex]
    ) {
        let rot = simd_float4x4(simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0))) * gravityRot
        func toWorld(_ local: SIMD3<Float>) -> SIMD3<Float> {
            let r = rot * SIMD4<Float>(local.x, local.y, local.z, 1.0)
            return center + SIMD3<Float>(r.x, r.y, r.z)
        }
        let sx = slotW * 0.5
        let sy = hy + 0.08
        let sz = hz + 0.06
        let slotColor: SIMD4<Float>
        switch decision {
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
            appendSegment(w0, w1, color: slotColor, into: &out)
            appendSegment(w1, w2, color: slotColor, into: &out)
            appendSegment(w2, w3, color: slotColor, into: &out)
            appendSegment(w3, w0, color: slotColor, into: &out)
        }
    }

    private static func appendSurfaceReticle(
        _ reticle: SurfaceReticleState,
        into lines: inout [OverlayColoredVertex],
        points: inout [OverlayColoredVertex]
    ) {
        let n = simd_length(reticle.worldNormal) > 1e-4 ? simd_normalize(reticle.worldNormal) : SIMD3<Float>(0, 1, 0)
        let ref = abs(n.y) < 0.9 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)
        let tangentU = simd_normalize(simd_cross(n, ref))
        let tangentV = simd_cross(n, tangentU)

        let ringCol =
            reticle.isSnappedToPlane
            ? SIMD4<Float>(1.0, 0.92, 0.25, 0.95)  // Crisp Measure-style yellow when snapped to real plane
            : SIMD4<Float>(1.0, 1.0, 1.0, 0.80)

        let segments = 24
        let r = max(0.015, reticle.radiusMeters)
        let lift = n * 0.002  // 2mm above plane to avoid z-ambiguity
        let center = reticle.worldPosition + lift

        for i in 0..<segments {
            let a0 = (Float(i) / Float(segments)) * 2.0 * Float.pi
            let a1 = (Float(i + 1) / Float(segments)) * 2.0 * Float.pi
            let p0 = center + (tangentU * cos(a0) + tangentV * sin(a0)) * r
            let p1 = center + (tangentU * cos(a1) + tangentV * sin(a1)) * r
            appendSegment(p0, p1, color: ringCol, into: &lines)
        }

        // Inner center crosshair + short normal indicator
        let crossLen = r * 0.35
        appendSegment(center - tangentU * crossLen, center + tangentU * crossLen, color: ringCol, into: &lines)
        appendSegment(center - tangentV * crossLen, center + tangentV * crossLen, color: ringCol, into: &lines)
        appendSegment(center, center + n * (r * 0.7), color: SIMD4<Float>(0.30, 0.95, 1.0, 0.90), into: &lines)
        points.append(OverlayColoredVertex(position: center, color: ringCol))
    }

    private static func colorForFace(_ state: PrimitiveFaceState?) -> SIMD4<Float> {
        guard let state else { return SIMD4<Float>(0.95, 0.72, 0.20, 0.85) }
        switch state.observability {
        case .observed:
            return SIMD4<Float>(0.15, 0.98, 0.52, 1.0)
        case .userMeasured:
            return SIMD4<Float>(0.20, 0.72, 1.0, 1.0)
        case .constrained:
            return SIMD4<Float>(0.40, 0.92, 0.82, 0.95)
        case .inferred, .userAssumed:
            return SIMD4<Float>(1.0, 0.68, 0.15, 0.90)
        case .unknown:
            return SIMD4<Float>(0.80, 0.35, 1.0, 0.95)
        }
    }

    private static func appendSegment(_ a: SIMD3<Float>, _ b: SIMD3<Float>, color: SIMD4<Float>, into out: inout [OverlayColoredVertex]) {
        out.append(OverlayColoredVertex(position: a, color: color))
        out.append(OverlayColoredVertex(position: b, color: color))
    }

    private static func appendDashedSegment(
        _ a: SIMD3<Float>,
        _ b: SIMD3<Float>,
        color: SIMD4<Float>,
        dashCount: Int,
        into out: inout [OverlayColoredVertex]
    ) {
        let count = max(2, dashCount)
        let step = 1.0 / Float(count)
        let span = b - a
        for i in 0..<count {
            let t0 = Float(i) * step
            let t1 = min(1.0, t0 + step * 0.55)
            out.append(OverlayColoredVertex(position: a + span * t0, color: color))
            out.append(OverlayColoredVertex(position: a + span * t1, color: color))
        }
    }
}
