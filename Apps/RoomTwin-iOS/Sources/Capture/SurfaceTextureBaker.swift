import ARKit
import CoreImage
import Foundation
import Metal
import RoomTwinCore
import SceneKit
import UIKit
import simd

public enum Model3DPreviewMode: String, CaseIterable, Sendable {
    case texturedBox = "贴图(规则)"
    case realMesh = "真实网格"
    case geometry = "纯几何"
}

/// Compact multi-view RGB + LiDAR Depth keyframe cached during scanning for exact 3D-to-2D projective texture baking.
public struct CameraTextureKeyframe: @unchecked Sendable {
    public let rgbaPixels: [UInt8]
    public let width: Int
    public let height: Int
    public let depthMeters: [Float]?
    public let depthWidth: Int
    public let depthHeight: Int
    public let cameraTransform: simd_float4x4
    /// Scaled intrinsics matching `width` x `height`.
    public let intrinsics: simd_float3x3
    public let timestamp: Double

    public var cameraWorldPosition: SIMD3<Float> {
        SIMD3<Float>(cameraTransform.columns.3.x, cameraTransform.columns.3.y, cameraTransform.columns.3.z)
    }
}

public struct BakedObjectTextures: @unchecked Sendable {
    public var faceImages: [PrimitiveFace: UIImage]
    public var observedFaces: Set<PrimitiveFace>
    public var keyframeCountUsed: Int

    public init(faceImages: [PrimitiveFace: UIImage] = [:], observedFaces: Set<PrimitiveFace> = [], keyframeCountUsed: Int = 0) {
        self.faceImages = faceImages
        self.observedFaces = observedFaces
        self.keyframeCountUsed = keyframeCountUsed
    }
}

/// Exact per-texel multi-view 3D-to-2D projective texture baker with LiDAR depth-consistency gating.
/// - Never clamps out-of-frame corners (eliminates homography skew & edge smearing).
/// - Stitches multiple close-up views seamlessly across large cabinets / doors.
/// - Rejects background wall/floor bleed & foreground occluders via per-keyframe LiDAR depth maps.
public enum SurfaceTextureBaker {
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    /// Extracts a compact `640px` top-down RGBA8 buffer + optional Float32 LiDAR depth buffer from an ARFrame.
    public static func makeKeyframe(
        pixelBuffer: CVPixelBuffer,
        depthMap: CVPixelBuffer?,
        cameraTransform: simd_float4x4,
        intrinsics: simd_float3x3,
        timestamp: Double
    ) -> CameraTextureKeyframe? {
        let srcW = CVPixelBufferGetWidth(pixelBuffer)
        let srcH = CVPixelBufferGetHeight(pixelBuffer)
        guard srcW > 0, srcH > 0 else { return nil }

        let targetW: CGFloat = 640.0
        let scale = min(1.0, targetW / CGFloat(srcW))
        let dstW = max(64, Int(CGFloat(srcW) * scale))
        let dstH = max(64, Int(CGFloat(srcH) * scale))

        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
            .transformed(by: CGAffineTransform(scaleX: CGFloat(dstW) / CGFloat(srcW), y: CGFloat(dstH) / CGFloat(srcH)))
        guard let cg = ciContext.createCGImage(ciImage, from: CGRect(x: 0, y: 0, width: dstW, height: dstH)) else {
            return nil
        }

        var rgba = [UInt8](repeating: 0, count: dstW * dstH * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let drawn: Bool = rgba.withUnsafeMutableBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress,
                let ctx = CGContext(
                    data: ptr,
                    width: dstW,
                    height: dstH,
                    bitsPerComponent: 8,
                    bytesPerRow: dstW * 4,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                )
            else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
            return true
        }
        guard drawn else { return nil }

        var depthCopy: [Float]?
        var dW = 0
        var dH = 0
        if let depthMap {
            CVPixelBufferLockBaseAddress(depthMap, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }
            dW = CVPixelBufferGetWidth(depthMap)
            dH = CVPixelBufferGetHeight(depthMap)
            let dRow = CVPixelBufferGetBytesPerRow(depthMap)
            if dW > 0, dH > 0, let base = CVPixelBufferGetBaseAddress(depthMap) {
                var arr = [Float](repeating: 0, count: dW * dH)
                for y in 0..<dH {
                    let rowPtr = base.advanced(by: y * dRow).assumingMemoryBound(to: Float.self)
                    for x in 0..<dW {
                        arr[y * dW + x] = rowPtr[x]
                    }
                }
                depthCopy = arr
            }
        }

        let sx = Float(dstW) / Float(srcW)
        let sy = Float(dstH) / Float(srcH)
        var scaledK = intrinsics
        scaledK.columns.0.x *= sx
        scaledK.columns.2.x *= sx
        scaledK.columns.1.y *= sy
        scaledK.columns.2.y *= sy

        return CameraTextureKeyframe(
            rgbaPixels: rgba,
            width: dstW,
            height: dstH,
            depthMeters: depthCopy,
            depthWidth: dW,
            depthHeight: dH,
            cameraTransform: cameraTransform,
            intrinsics: scaledK,
            timestamp: timestamp
        )
    }

    /// Bakes all 6 faces (or front/back for Planar) using exact per-texel multi-view projective sampling.
    public static func bakeTextures(
        shape: FittedShapeState,
        primitive: PrimitiveBoxState,
        opticalKind: SurfaceOpticalKind,
        keyframes: [CameraTextureKeyframe]
    ) -> BakedObjectTextures {
        var result = BakedObjectTextures(keyframeCountUsed: keyframes.count)

        if shape.detectedKind == .planar {
            let c = SIMD3<Float>(Float(shape.centerX), Float(shape.centerY), Float(shape.centerZ))
            let u = simd_normalize(shape.planeAxisUWorld)
            let v = simd_normalize(shape.planeAxisVWorld)
            let n = simd_normalize(shape.planeNormalWorld)
            let hw = Float(max(0.05, shape.planeWidthMeters * 0.5))
            let hh = Float(max(0.05, shape.planeHeightMeters * 0.5))

            let tl = c - u * hw + v * hh
            let tr = c + u * hw + v * hh
            let bl = c - u * hw - v * hh
            let fallback = makeProceduralFaceTexture(
                label: opticalKind.rejectsInteriorDepth ? opticalKind.displayName : "正面",
                subtitle: "单面扫描",
                observed: false,
                opticalKind: opticalKind
            )
            if let photo = bakeFaceProjective(
                tl: tl, tr: tr, bl: bl, normal: n, keyframes: keyframes, fallbackImage: fallback, maxTexDim: 384, depthToleranceMeters: 0.11
            ) {
                result.faceImages[.frontPosZ] =
                    opticalKind.rejectsInteriorDepth ? tintOpticalOverlay(image: photo, kind: opticalKind) : photo
                result.observedFaces.insert(.frontPosZ)
            } else {
                result.faceImages[.frontPosZ] = fallback
            }
            for f in PrimitiveFace.allCases where f != .frontPosZ {
                result.faceImages[f] = makeProceduralFaceTexture(
                    label: chineseLabel(for: f),
                    subtitle: f == .backNegZ ? "背面 · 厚度未测" : "边沿",
                    observed: false,
                    opticalKind: opticalKind
                )
            }
            return result
        }

        if shape.detectedKind == .cylinder {
            let c = SIMD3<Float>(
                Float(primitive.centerWorld.x), Float(primitive.centerWorld.y), Float(primitive.centerWorld.z))
            let yaw = Float(primitive.yawRadians)
            let cy = cos(yaw)
            let sy = sin(yaw)
            let axX = SIMD3<Float>(cy, 0, -sy)
            let axY = SIMD3<Float>(0, 1, 0)
            let axZ = SIMD3<Float>(sy, 0, cy)
            let r = Float(max(0.02, shape.cylinderRadiusMeters > 0 ? shape.cylinderRadiusMeters : primitive.widthMeters * 0.5))
            let h = Float(max(0.04, shape.cylinderHeightMeters > 0 ? shape.cylinderHeightMeters : primitive.heightMeters))
            let hy = h * 0.5

            let sideFallback = makeProceduralFaceTexture(
                label: "柱面", subtitle: "360° 展开", observed: false, opticalKind: opticalKind)
            if let sideAtlas = bakeCylindricalSideAtlas(
                center: c, axX: axX, axY: axY, axZ: axZ, radius: r, height: h,
                keyframes: keyframes, fallbackImage: sideFallback, depthToleranceMeters: 0.12
            ) {
                result.faceImages[.frontPosZ] =
                    opticalKind.rejectsInteriorDepth ? tintOpticalOverlay(image: sideAtlas, kind: opticalKind) : sideAtlas
                result.observedFaces.insert(.frontPosZ)
            } else {
                result.faceImages[.frontPosZ] = sideFallback
            }

            // Top & bottom circular caps
            let topFallback = makeProceduralFaceTexture(label: "顶面", subtitle: "未拍到 · 外推", observed: false, opticalKind: opticalKind)
            let topTL = c - axX * r + axY * hy - axZ * r
            let topTR = c + axX * r + axY * hy - axZ * r
            let topBL = c - axX * r + axY * hy + axZ * r
            if let topImg = bakeFaceProjective(
                tl: topTL, tr: topTR, bl: topBL, normal: axY, keyframes: keyframes,
                fallbackImage: topFallback, maxTexDim: 320, depthToleranceMeters: 0.11
            ) {
                result.faceImages[.topPosY] = topImg
                result.observedFaces.insert(.topPosY)
            } else {
                result.faceImages[.topPosY] = topFallback
            }

            let botFallback = makeProceduralFaceTexture(label: "底面", subtitle: "贴地底面", observed: false, opticalKind: opticalKind)
            let botTL = c - axX * r - axY * hy + axZ * r
            let botTR = c + axX * r - axY * hy + axZ * r
            let botBL = c - axX * r - axY * hy - axZ * r
            if let botImg = bakeFaceProjective(
                tl: botTL, tr: botTR, bl: botBL, normal: -axY, keyframes: keyframes,
                fallbackImage: botFallback, maxTexDim: 320, depthToleranceMeters: 0.11
            ) {
                result.faceImages[.bottomNegY] = botImg
                result.observedFaces.insert(.bottomNegY)
            } else {
                result.faceImages[.bottomNegY] = botFallback
            }

            for f in [PrimitiveFace.backNegZ, .leftNegX, .rightPosX] {
                result.faceImages[f] = result.faceImages[.frontPosZ]
            }
            return result
        }

        let c = SIMD3<Float>(
            Float(primitive.centerWorld.x), Float(primitive.centerWorld.y), Float(primitive.centerWorld.z))
        let yaw = Float(primitive.yawRadians)
        let cy = cos(yaw)
        let sy = sin(yaw)
        let axX = SIMD3<Float>(cy, 0, -sy)
        let axY = SIMD3<Float>(0, 1, 0)
        let axZ = SIMD3<Float>(sy, 0, cy)
        let hx = Float(max(0.02, primitive.widthMeters * 0.5))
        let hy = Float(max(0.02, primitive.heightMeters * 0.5))
        let hz = Float(max(0.02, primitive.depthMeters * 0.5))

        func worldPt(_ lx: Float, _ ly: Float, _ lz: Float) -> SIMD3<Float> {
            c + axX * lx + axY * ly + axZ * lz
        }

        let faceSpecs: [(face: PrimitiveFace, normal: SIMD3<Float>, tl: SIMD3<Float>, tr: SIMD3<Float>, bl: SIMD3<Float>)] = [
            (.frontPosZ, axZ, worldPt(-hx, hy, hz), worldPt(hx, hy, hz), worldPt(-hx, -hy, hz)),
            (.backNegZ, -axZ, worldPt(hx, hy, -hz), worldPt(-hx, hy, -hz), worldPt(hx, -hy, -hz)),
            (.rightPosX, axX, worldPt(hx, hy, hz), worldPt(hx, hy, -hz), worldPt(hx, -hy, hz)),
            (.leftNegX, -axX, worldPt(-hx, hy, -hz), worldPt(-hx, hy, hz), worldPt(-hx, -hy, -hz)),
            (.topPosY, axY, worldPt(-hx, hy, -hz), worldPt(hx, hy, -hz), worldPt(-hx, hy, hz)),
            (.bottomNegY, -axY, worldPt(-hx, -hy, hz), worldPt(hx, -hy, hz), worldPt(-hx, -hy, -hz)),
        ]

        for spec in faceSpecs {
            let faceState = primitive.faces.first { $0.face == spec.face }
            let subtitle: String
            if faceState?.hypothesis == .unboundedUnknown {
                subtitle = "未知面"
            } else if spec.face == .bottomNegY {
                subtitle = "贴地底面"
            } else {
                subtitle = "未拍到 · 外推"
            }
            let fallback = makeProceduralFaceTexture(
                label: chineseLabel(for: spec.face),
                subtitle: subtitle,
                observed: false,
                opticalKind: opticalKind
            )

            if spec.face != .bottomNegY,
                let photo = bakeFaceProjective(
                    tl: spec.tl, tr: spec.tr, bl: spec.bl, normal: spec.normal, keyframes: keyframes,
                    fallbackImage: fallback, maxTexDim: 320, depthToleranceMeters: 0.11
                )
            {
                result.faceImages[spec.face] =
                    opticalKind.rejectsInteriorDepth ? tintOpticalOverlay(image: photo, kind: opticalKind) : photo
                result.observedFaces.insert(spec.face)
            } else {
                result.faceImages[spec.face] = fallback
            }
        }
        return result
    }

    /// Builds a clean `SCNScene` with an explicit rotatable `modelRoot` node for smooth 3-axis interaction.
    /// Supports 3 modes: Textured Clean Box (with optional top-clutter trim), Real Scanned Colored LiDAR Mesh, and Clean Geometry.
    public static func buildPreviewScene(
        shape: FittedShapeState,
        primitive: PrimitiveBoxState,
        textures: BakedObjectTextures,
        opticalKind: SurfaceOpticalKind,
        previewMode: Model3DPreviewMode,
        realMesh: RealScannedTriangleMesh? = nil,
        realMeshVertexColors: [SIMD4<Float>]? = nil,
        trimTopMeters: Double = 0.0,
        contourSegments: [(SIMD3<Float>, SIMD3<Float>)] = []
    ) -> (scene: SCNScene, modelRoot: SCNNode) {
        let scene = SCNScene()
        let modelRoot = SCNNode()
        modelRoot.name = "RoomTwinModelRoot"
        scene.rootNode.addChildNode(modelRoot)

        let rawH = shape.detectedKind == .planar ? shape.planeHeightMeters : primitive.heightMeters
        let trimmedH = max(0.04, rawH - max(0.0, trimTopMeters))
        let w = CGFloat(max(0.03, shape.detectedKind == .planar ? shape.planeWidthMeters : primitive.widthMeters))
        let h = CGFloat(trimmedH)
        let d = CGFloat(
            shape.detectedKind == .planar
                ? max(0.014, shape.depthObserved ? primitive.depthMeters : 0.014)
                : max(0.03, primitive.depthMeters)
        )
        let showTextures = (previewMode == .texturedBox)

        if previewMode == .realMesh, let mesh = realMesh, !mesh.isEmpty {
            let meshNode = makeColoredRealMeshNode(mesh: mesh, vertexColors: realMeshVertexColors)
            modelRoot.addChildNode(meshNode)
        } else {
            func makeMat(for face: PrimitiveFace) -> SCNMaterial {
                let mat = SCNMaterial()
                if showTextures {
                    mat.lightingModel = .physicallyBased
                    mat.diffuse.contents =
                        textures.faceImages[face]
                        ?? makeProceduralFaceTexture(
                            label: chineseLabel(for: face), subtitle: "", observed: false, opticalKind: opticalKind)
                    switch opticalKind {
                    case .mirror:
                        mat.metalness.contents = 0.85
                        mat.roughness.contents = 0.08
                    case .glassWindow:
                        mat.metalness.contents = 0.15
                        mat.roughness.contents = 0.10
                        mat.transparency = 0.72
                    case .glossyMetal:
                        mat.metalness.contents = 0.78
                        mat.roughness.contents = 0.22
                    case .standard:
                        mat.metalness.contents = 0.03
                        mat.roughness.contents = 0.82
                    }
                } else {
                    mat.lightingModel = .blinn
                    let isObserved = textures.observedFaces.contains(face)
                    mat.diffuse.contents =
                        isObserved
                        ? UIColor(red: 0.16, green: 0.56, blue: 0.62, alpha: 0.55)
                        : UIColor(red: 0.28, green: 0.30, blue: 0.36, alpha: 0.38)
                    mat.isDoubleSided = true
                }
                return mat
            }

            if shape.detectedKind == .cylinder {
                let radius = CGFloat(
                    max(0.02, shape.cylinderRadiusMeters > 0 ? shape.cylinderRadiusMeters : primitive.widthMeters * 0.5))
                let cyl = SCNCylinder(radius: radius, height: h)
                cyl.radialSegmentCount = 36
                cyl.materials = [makeMat(for: .frontPosZ), makeMat(for: .topPosY), makeMat(for: .bottomNegY)]
                modelRoot.addChildNode(SCNNode(geometry: cyl))
            } else {
                let box = SCNBox(width: w, height: h, length: d, chamferRadius: showTextures ? min(w, h, d) * 0.008 : 0)
                box.materials = [
                    makeMat(for: .frontPosZ),
                    makeMat(for: .rightPosX),
                    makeMat(for: .backNegZ),
                    makeMat(for: .leftNegX),
                    makeMat(for: .topPosY),
                    makeMat(for: .bottomNegY),
                ]
                modelRoot.addChildNode(SCNNode(geometry: box))
            }

            if previewMode == .geometry {
                modelRoot.addChildNode(makeWireframeBoxNode(width: Float(w), height: Float(h), depth: Float(d)))
                if !contourSegments.isEmpty {
                    // Transform world-axis contour offsets into the canonical fitted local frame!
                    let toFittedLocal: (SIMD3<Float>) -> SIMD3<Float>
                    if shape.detectedKind == .planar {
                        let u = shape.planeAxisUWorld
                        let v = shape.planeAxisVWorld
                        let n = shape.planeNormalWorld
                        toFittedLocal = { p in
                            SIMD3<Float>(simd_dot(p, u), simd_dot(p, v), simd_dot(p, n))
                        }
                    } else {
                        let c = Float(cos(-shape.yawRadians))
                        let s = Float(sin(-shape.yawRadians))
                        toFittedLocal = { p in
                            SIMD3<Float>(c * p.x + s * p.z, p.y, -s * p.x + c * p.z)
                        }
                    }
                    let localSegs = contourSegments.map { (toFittedLocal($0.0), toFittedLocal($0.1)) }
                    modelRoot.addChildNode(makeContourLinesNode(segments: localSegs))
                }
            }
        }

        let maxDim = Float(max(w, max(h, d)))
        let camera = SCNCamera()
        camera.fieldOfView = 42
        camera.zNear = 0.02
        camera.zFar = 30.0
        let camNode = SCNNode()
        camNode.name = "RoomTwinPreviewCamera"
        camNode.camera = camera
        camNode.position = SCNVector3(0, 0, max(0.65, maxDim * 2.15))
        scene.rootNode.addChildNode(camNode)

        modelRoot.simdOrientation =
            simd_quatf(angle: 0.28, axis: SIMD3<Float>(1, 0, 0))
            * simd_quatf(angle: -0.48, axis: SIMD3<Float>(0, 1, 0))

        let keyLight = SCNLight()
        keyLight.type = .directional
        keyLight.intensity = 900
        let keyNode = SCNNode()
        keyNode.light = keyLight
        keyNode.eulerAngles = SCNVector3(-Float.pi / 4.0, Float.pi / 5.0, 0)
        scene.rootNode.addChildNode(keyNode)

        let backLight = SCNLight()
        backLight.type = .directional
        backLight.intensity = 380
        let backNode = SCNNode()
        backNode.light = backLight
        backNode.eulerAngles = SCNVector3(Float.pi / 6.0, -Float.pi * 0.75, 0)
        scene.rootNode.addChildNode(backNode)

        let ambLight = SCNLight()
        ambLight.type = .ambient
        ambLight.intensity = 620
        ambLight.color = UIColor(white: 0.96, alpha: 1.0)
        let ambNode = SCNNode()
        ambNode.light = ambLight
        scene.rootNode.addChildNode(ambNode)

        return (scene, modelRoot)
    }

    public static func exportTexturedUSDZ(
        shape: FittedShapeState,
        primitive: PrimitiveBoxState,
        textures: BakedObjectTextures,
        opticalKind: SurfaceOpticalKind,
        name: String,
        previewMode: Model3DPreviewMode = .texturedBox,
        realMesh: RealScannedTriangleMesh? = nil,
        realMeshVertexColors: [SIMD4<Float>]? = nil,
        trimTopMeters: Double = 0.0
    ) -> URL? {
        let exportMode: Model3DPreviewMode = (previewMode == .realMesh && realMesh?.isEmpty == false) ? .realMesh : .texturedBox
        let (scene, modelRoot) = buildPreviewScene(
            shape: shape,
            primitive: primitive,
            textures: textures,
            opticalKind: opticalKind,
            previewMode: exportMode,
            realMesh: realMesh,
            realMeshVertexColors: realMeshVertexColors,
            trimTopMeters: trimTopMeters
        )
        modelRoot.simdOrientation = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
        scene.rootNode.childNode(withName: "RoomTwinPreviewCamera", recursively: false)?.removeFromParentNode()

        let asciiName = name.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) && $0.isASCII ? Character($0) : "_" }
        let clean = String(asciiName).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        let suffix = (exportMode == .realMesh) ? "_Mesh" : ""
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("RoomTwin_\(clean.isEmpty ? "Asset" : clean)\(suffix).usdz")
        try? FileManager.default.removeItem(at: url)
        let ok = scene.write(to: url, options: nil, delegate: nil, progressHandler: nil)
        return ok ? url : nil
    }

    /// Projects multi-view RGB keyframes onto every vertex of the real LiDAR triangle mesh (preserving 3D bumps & tabletop items).
    public static func bakeRealMeshVertexColors(
        mesh: RealScannedTriangleMesh,
        keyframes: [CameraTextureKeyframe]
    ) -> [SIMD4<Float>] {
        let defaultCol = SIMD4<Float>(0.55, 0.58, 0.64, 1.0)
        guard !mesh.worldVertices.isEmpty, !keyframes.isEmpty else {
            return Array(repeating: defaultCol, count: mesh.localVertices.count)
        }
        let prepared = keyframes.map { kf in
            (kf: kf, viewMat: simd_inverse(kf.cameraTransform), camPos: kf.cameraWorldPosition)
        }
        var colors: [SIMD4<Float>] = []
        colors.reserveCapacity(mesh.worldVertices.count)

        for pW in mesh.worldVertices {
            var rAcc: Float = 0, gAcc: Float = 0, bAcc: Float = 0, wAcc: Float = 0
            for item in prepared {
                let pCam = item.viewMat * SIMD4<Float>(pW.x, pW.y, pW.z, 1.0)
                let z = -pCam.z
                if z <= 0.08 || z > 6.0 { continue }
                let kf = item.kf
                let u = kf.intrinsics.columns.0.x * (pCam.x / z) + kf.intrinsics.columns.2.x
                let v = kf.intrinsics.columns.2.y - kf.intrinsics.columns.1.y * (pCam.y / z)
                if u < 1 || u >= Float(kf.width - 2) || v < 1 || v >= Float(kf.height - 2) { continue }
                if let dArr = kf.depthMeters, kf.depthWidth > 0, kf.depthHeight > 0 {
                    let du = min(kf.depthWidth - 1, max(0, Int((u / Float(kf.width)) * Float(kf.depthWidth))))
                    let dv = min(kf.depthHeight - 1, max(0, Int((v / Float(kf.height)) * Float(kf.depthHeight))))
                    let mz = dArr[dv * kf.depthWidth + du]
                    if mz.isFinite && mz > 0.1 && abs(mz - z) > 0.18 { continue }
                }
                let dist = max(0.15, simd_distance(item.camPos, pW))
                let w = 1.0 / (dist * dist)
                let idx = (Int(v) * kf.width + Int(u)) * 4
                rAcc += (Float(kf.rgbaPixels[idx]) / 255.0) * w
                gAcc += (Float(kf.rgbaPixels[idx + 1]) / 255.0) * w
                bAcc += (Float(kf.rgbaPixels[idx + 2]) / 255.0) * w
                wAcc += w
            }
            if wAcc > 1e-6 {
                colors.append(SIMD4<Float>(rAcc / wAcc, gAcc / wAcc, bAcc / wAcc, 1.0))
            } else {
                colors.append(defaultCol)
            }
        }
        return colors
    }

    private static func makeColoredRealMeshNode(
        mesh: RealScannedTriangleMesh,
        vertexColors: [SIMD4<Float>]?
    ) -> SCNNode {
        let verts = mesh.localVertices.map { SCNVector3($0.x, $0.y, $0.z) }
        let norms = mesh.normals.map { SCNVector3($0.x, $0.y, $0.z) }
        let vSrc = SCNGeometrySource(vertices: verts)
        let nSrc = SCNGeometrySource(normals: norms)
        var sources = [vSrc, nSrc]

        if let cols = vertexColors, cols.count == verts.count {
            let colorData = cols.withUnsafeBytes { Data($0) }
            let cSrc = SCNGeometrySource(
                data: colorData,
                semantic: .color,
                vectorCount: cols.count,
                usesFloatComponents: true,
                componentsPerVector: 4,
                bytesPerComponent: MemoryLayout<Float>.size,
                dataOffset: 0,
                dataStride: MemoryLayout<SIMD4<Float>>.stride
            )
            sources.append(cSrc)
        }

        let elem = SCNGeometryElement(indices: mesh.indices, primitiveType: .triangles)
        let geom = SCNGeometry(sources: sources, elements: [elem])
        let mat = SCNMaterial()
        mat.lightingModel = .blinn
        mat.isDoubleSided = true
        if vertexColors == nil {
            mat.diffuse.contents = UIColor(red: 0.45, green: 0.72, blue: 0.80, alpha: 1.0)
        }
        geom.materials = [mat]
        return SCNNode(geometry: geom)
    }

    // MARK: - Persistent Asset Texture Cache & Metal Upload for AR Placement

    private static func textureDirectory(for assetId: String) -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("RoomTwinAssets/Textures/\(assetId)", isDirectory: true)
    }

    public static func saveAssetTextures(assetId: String, textures: BakedObjectTextures) {
        let dir = textureDirectory(for: assetId)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (face, img) in textures.faceImages {
            if let data = img.pngData() {
                try? data.write(to: dir.appendingPathComponent("\(face.rawValue).png"), options: .atomic)
            }
        }
    }

    public static func loadAssetTextures(assetId: String) -> BakedObjectTextures? {
        let dir = textureDirectory(for: assetId)
        guard FileManager.default.fileExists(atPath: dir.path) else { return nil }
        var loaded = BakedObjectTextures()
        for face in PrimitiveFace.allCases {
            let fileURL = dir.appendingPathComponent("\(face.rawValue).png")
            if let data = try? Data(contentsOf: fileURL), let img = UIImage(data: data) {
                loaded.faceImages[face] = img
                loaded.observedFaces.insert(face)
            }
        }
        return loaded.faceImages.isEmpty ? nil : loaded
    }

    public static func makeMetalTextures(
        from textures: BakedObjectTextures,
        renderer: MetalOverlayRenderer
    ) -> [PrimitiveFace: MTLTexture] {
        var out: [PrimitiveFace: MTLTexture] = [:]
        for (face, img) in textures.faceImages {
            let size = 256
            let rgba = renderImageToRGBA(img, size: size)
            if let mtlTex = renderer.makeTexture(rgbaBytes: rgba, width: size, height: size) {
                out[face] = mtlTex
            }
        }
        return out
    }

    public static func makeProceduralPresetTextures(
        name: String,
        opticalKind: SurfaceOpticalKind = .standard
    ) -> BakedObjectTextures {
        var result = BakedObjectTextures()
        for face in PrimitiveFace.allCases {
            result.faceImages[face] = makeProceduralFaceTexture(
                label: chineseLabel(for: face),
                subtitle: name,
                observed: face == .frontPosZ,
                opticalKind: opticalKind
            )
        }
        return result
    }

    /// Retakes and rectifies a single face's texture directly from a live camera keyframe.
    /// First tries exact 3D pinhole homography projection onto that face; if the user moved out of alignment,
    /// cleanly extracts an aspect-matched portrait-upright centered crop so manual face retake NEVER fails!
    public static func bakeSingleFaceFromRetake(
        face: PrimitiveFace,
        shape: FittedShapeState,
        primitive: PrimitiveBoxState,
        opticalKind: SurfaceOpticalKind,
        keyframe: CameraTextureKeyframe,
        existingImage: UIImage? = nil
    ) -> UIImage? {
        let c = SIMD3<Float>(
            Float(primitive.centerWorld.x), Float(primitive.centerWorld.y), Float(primitive.centerWorld.z))
        let yaw = Float(primitive.yawRadians)
        let cy = cos(yaw)
        let sy = sin(yaw)
        let axX = SIMD3<Float>(cy, 0, -sy)
        let axY = SIMD3<Float>(0, 1, 0)
        let axZ = SIMD3<Float>(sy, 0, cy)
        let hx = Float(max(0.02, primitive.widthMeters * 0.5))
        let hy = Float(max(0.02, primitive.heightMeters * 0.5))
        let hz = Float(max(0.02, primitive.depthMeters * 0.5))
        func worldPt(_ lx: Float, _ ly: Float, _ lz: Float) -> SIMD3<Float> {
            c + axX * lx + axY * ly + axZ * lz
        }

        let spec: (normal: SIMD3<Float>, tl: SIMD3<Float>, tr: SIMD3<Float>, bl: SIMD3<Float>, aspect: Float)
        if shape.detectedKind == .planar && (face == .frontPosZ || face == .backNegZ) {
            // Rectify horizontal, vertical, or tilted planar retakes in the exact saved intrinsic plane basis!
            let pc = SIMD3<Float>(Float(shape.centerX), Float(shape.centerY), Float(shape.centerZ))
            let pu = shape.planeAxisUWorld
            let pv = shape.planeAxisVWorld
            let pn = shape.planeNormalWorld
            let hw = Float(max(0.02, shape.planeWidthMeters * 0.5))
            let hh = Float(max(0.02, shape.planeHeightMeters * 0.5))
            if face == .frontPosZ {
                spec = (pn, pc - pu * hw + pv * hh, pc + pu * hw + pv * hh, pc - pu * hw - pv * hh, hw / hh)
            } else {
                spec = (-pn, pc + pu * hw + pv * hh, pc - pu * hw + pv * hh, pc + pu * hw - pv * hh, hw / hh)
            }
        } else {
            switch face {
            case .frontPosZ:
                spec = (axZ, worldPt(-hx, hy, hz), worldPt(hx, hy, hz), worldPt(-hx, -hy, hz), hx / hy)
            case .backNegZ:
                spec = (-axZ, worldPt(hx, hy, -hz), worldPt(-hx, hy, -hz), worldPt(hx, -hy, -hz), hx / hy)
            case .rightPosX:
                spec = (axX, worldPt(hx, hy, hz), worldPt(hx, hy, -hz), worldPt(hx, -hy, hz), hz / hy)
            case .leftNegX:
                spec = (-axX, worldPt(-hx, hy, -hz), worldPt(-hx, hy, hz), worldPt(-hx, -hy, -hz), hz / hy)
            case .topPosY:
                spec = (axY, worldPt(-hx, hy, -hz), worldPt(hx, hy, -hz), worldPt(-hx, hy, hz), hx / hz)
            case .bottomNegY:
                spec = (-axY, worldPt(-hx, -hy, hz), worldPt(hx, -hy, hz), worldPt(-hx, -hy, -hz), hx / hz)
            }
        }

        let fallback = makeProceduralFaceTexture(
            label: chineseLabel(for: face), subtitle: "补拍", observed: true, opticalKind: opticalKind)
        if shape.detectedKind == .cylinder && face == .frontPosZ {
            let r = Float(max(0.02, shape.cylinderRadiusMeters > 0 ? shape.cylinderRadiusMeters : primitive.widthMeters * 0.5))
            let h = Float(max(0.04, shape.cylinderHeightMeters > 0 ? shape.cylinderHeightMeters : primitive.heightMeters))
            // Preserve the existing 360° cylindrical atlas for unobserved back/side texels while updating the newly retaken arc!
            if let cylAtlas = bakeCylindricalSideAtlas(
                center: c, axX: axX, axY: axY, axZ: axZ, radius: r, height: h,
                keyframes: [keyframe], fallbackImage: existingImage ?? fallback, depthToleranceMeters: 0.16
            ) {
                return opticalKind.rejectsInteriorDepth ? tintOpticalOverlay(image: cylAtlas, kind: opticalKind) : cylAtlas
            }
        }
        if let rectified = bakeFaceProjective(
            tl: spec.tl, tr: spec.tr, bl: spec.bl, normal: spec.normal,
            keyframes: [keyframe], fallbackImage: existingImage ?? fallback, maxTexDim: 384, depthToleranceMeters: 0.16
        ) {
            return opticalKind.rejectsInteriorDepth ? tintOpticalOverlay(image: rectified, kind: opticalKind) : rectified
        }

        // Guaranteed upright portrait-rotated centered crop matching face aspect ratio (when user retakes freehand)
        guard let rawLandscape = makeUIImage(fromRGBA: keyframe.rgbaPixels, width: keyframe.width, height: keyframe.height),
            let cg = rawLandscape.cgImage
        else { return nil }
        let upright = UIImage(cgImage: cg, scale: 1.0, orientation: .right)
        let uSize = upright.size
        let targetAspect = max(0.35, min(2.8, CGFloat(spec.aspect)))
        let cropW: CGFloat
        let cropH: CGFloat
        if uSize.width / uSize.height > targetAspect {
            cropH = uSize.height * 0.72
            cropW = cropH * targetAspect
        } else {
            cropW = uSize.width * 0.72
            cropH = cropW / targetAspect
        }
        let outW = max(128, min(384, Int(round(cropW))))
        let outH = max(128, min(384, Int(round(cropH))))
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: outW, height: outH))
        let cropped = renderer.image { _ in
            let scaleX = CGFloat(outW) / cropW
            let scaleY = CGFloat(outH) / cropH
            let drawRect = CGRect(
                x: -(uSize.width - cropW) * 0.5 * scaleX,
                y: -(uSize.height - cropH) * 0.5 * scaleY,
                width: uSize.width * scaleX,
                height: uSize.height * scaleY
            )
            upright.draw(in: drawRect)
        }
        return opticalKind.rejectsInteriorDepth ? tintOpticalOverlay(image: cropped, kind: opticalKind) : cropped
    }

    // MARK: - Principled Winner-Take-All Homography Stitching + Exposure Gain Leveling (Zero Ghosting!)

    /// Unwraps a 360° cylindrical side wall into a seamless UV atlas matching SceneKit's `SCNCylinder`
    /// parameterization (`theta = u * 2*pi`, `x = r * sin(theta)`, `z = r * cos(theta)`, `v = 0` at top),
    /// sampling the sharpest depth-gated keyframe around the entire circumference!
    private static func bakeCylindricalSideAtlas(
        center: SIMD3<Float>,
        axX: SIMD3<Float>,
        axY: SIMD3<Float>,
        axZ: SIMD3<Float>,
        radius: Float,
        height: Float,
        keyframes: [CameraTextureKeyframe],
        fallbackImage: UIImage,
        depthToleranceMeters: Float
    ) -> UIImage? {
        guard !keyframes.isEmpty else { return nil }
        struct PreparedCylKF {
            let kf: CameraTextureKeyframe
            let viewMat: simd_float4x4
            let camPos: SIMD3<Float>
            let fx: Float
            let fy: Float
            let cx: Float
            let cy: Float
            let imgW: Float
            let imgH: Float
        }
        let prepared: [PreparedCylKF] = keyframes.map { kf in
            PreparedCylKF(
                kf: kf,
                viewMat: simd_inverse(kf.cameraTransform),
                camPos: kf.cameraWorldPosition,
                fx: kf.intrinsics.columns.0.x,
                fy: kf.intrinsics.columns.1.y,
                cx: kf.intrinsics.columns.2.x,
                cy: kf.intrinsics.columns.2.y,
                imgW: Float(kf.width),
                imgH: Float(kf.height)
            )
        }

        let texW = 384
        let texH = 192
        var outBytes = renderImageToRGBA(fallbackImage, width: texW, height: texH)
        var observedCount = 0

        for py in 0..<texH {
            let v = (Float(py) + 0.5) / Float(texH)
            let ly = (0.5 - v) * height
            for px in 0..<texW {
                let uNorm = (Float(px) + 0.5) / Float(texW)
                let theta = uNorm * (2.0 * Float.pi)
                let st = sin(theta)
                let ct = cos(theta)
                let nW = axX * st + axZ * ct
                let pW = center + nW * radius + axY * ly

                var topScore: Float = -1
                var topRGB = SIMD3<Float>.zero

                for item in prepared {
                    let toCam = item.camPos - pW
                    let dist = simd_length(toCam)
                    guard dist > 0.12 else { continue }
                    let facing = simd_dot(nW, toCam / dist)
                    guard facing > 0.25 else { continue }

                    let pCam = item.viewMat * SIMD4<Float>(pW.x, pW.y, pW.z, 1.0)
                    let z = -pCam.z
                    if z <= 0.08 || z > 6.5 { continue }

                    let u = item.fx * (pCam.x / z) + item.cx
                    let vv = item.cy - item.fy * (pCam.y / z)
                    if u < 2 || u >= item.imgW - 2 || vv < 2 || vv >= item.imgH - 2 { continue }

                    let kf = item.kf
                    if let dMeters = kf.depthMeters, kf.depthWidth > 0, kf.depthHeight > 0 {
                        let du = min(kf.depthWidth - 1, max(0, Int((u / item.imgW) * Float(kf.depthWidth))))
                        let dv = min(kf.depthHeight - 1, max(0, Int((vv / item.imgH) * Float(kf.depthHeight))))
                        let zDepth = dMeters[dv * kf.depthWidth + du]
                        if zDepth.isFinite && zDepth > 0.05 && zDepth < 6.0 {
                            let adaptiveTol = max(depthToleranceMeters, 0.04 * z)
                            if abs(z - zDepth) > adaptiveTol { continue }
                        }
                    }

                    let score = (facing * facing) / max(0.35, z)
                    if score > topScore {
                        topScore = score
                        let x0 = Int(u)
                        let y0 = Int(vv)
                        let i00 = (y0 * kf.width + x0) * 4
                        topRGB = SIMD3<Float>(
                            Float(kf.rgbaPixels[i00]),
                            Float(kf.rgbaPixels[i00 + 1]),
                            Float(kf.rgbaPixels[i00 + 2])
                        )
                    }
                }

                if topScore > 0 {
                    observedCount += 1
                    let outIdx = (py * texW + px) * 4
                    outBytes[outIdx] = UInt8(max(0, min(255, Int(topRGB.x))))
                    outBytes[outIdx + 1] = UInt8(max(0, min(255, Int(topRGB.y))))
                    outBytes[outIdx + 2] = UInt8(max(0, min(255, Int(topRGB.z))))
                    outBytes[outIdx + 3] = 255
                }
            }
        }
        guard observedCount >= (texW * texH) / 40 else { return nil }
        return makeUIImage(fromRGBA: outBytes, width: texW, height: texH)
    }

    private static func bakeFaceProjective(
        tl: SIMD3<Float>,
        tr: SIMD3<Float>,
        bl: SIMD3<Float>,
        normal: SIMD3<Float>,
        keyframes: [CameraTextureKeyframe],
        fallbackImage: UIImage,
        maxTexDim: Int,
        depthToleranceMeters: Float
    ) -> UIImage? {
        guard !keyframes.isEmpty else { return nil }

        let uVec = tr - tl
        let vVec = bl - tl
        let faceW = max(0.05, simd_length(uVec))
        let faceH = max(0.05, simd_length(vVec))
        let texW: Int
        let texH: Int
        if faceW >= faceH {
            texW = maxTexDim
            texH = max(96, Int(round(Float(maxTexDim) * (faceH / faceW))))
        } else {
            texH = maxTexDim
            texW = max(96, Int(round(Float(maxTexDim) * (faceW / faceH))))
        }
        let faceCenter = tl + uVec * 0.5 + vVec * 0.5

        struct PreparedKF {
            let kf: CameraTextureKeyframe
            let viewMat: simd_float4x4
            let camPos: SIMD3<Float>
            let fx: Float
            let fy: Float
            let cx: Float
            let cy: Float
            let imgW: Float
            let imgH: Float
        }

        let prepared: [PreparedKF] = keyframes.compactMap { kf in
            let camPos = kf.cameraWorldPosition
            let toCam = camPos - faceCenter
            let dist = simd_length(toCam)
            guard dist > 0.12 else { return nil }
            let facing = simd_dot(normal, toCam / dist)
            guard facing > 0.25 else { return nil }
            return PreparedKF(
                kf: kf,
                viewMat: simd_inverse(kf.cameraTransform),
                camPos: camPos,
                fx: kf.intrinsics.columns.0.x,
                fy: kf.intrinsics.columns.1.y,
                cx: kf.intrinsics.columns.2.x,
                cy: kf.intrinsics.columns.2.y,
                imgW: Float(kf.width),
                imgH: Float(kf.height)
            )
        }
        guard !prepared.isEmpty else { return nil }

        func sampleBilinear(_ kf: CameraTextureKeyframe, u: Float, v: Float) -> SIMD3<Float> {
            let x0 = Int(u)
            let y0 = Int(v)
            let fxFrac = u - Float(x0)
            let fyFrac = v - Float(y0)
            let wStride = kf.width
            let i00 = (y0 * wStride + x0) * 4
            let i10 = i00 + 4
            let i01 = i00 + wStride * 4
            let i11 = i01 + 4
            let w00 = (1.0 - fxFrac) * (1.0 - fyFrac)
            let w10 = fxFrac * (1.0 - fyFrac)
            let w01 = (1.0 - fxFrac) * fyFrac
            let w11 = fxFrac * fyFrac
            let pix = kf.rgbaPixels
            let r = Float(pix[i00]) * w00 + Float(pix[i10]) * w10 + Float(pix[i01]) * w01 + Float(pix[i11]) * w11
            let g = Float(pix[i00 + 1]) * w00 + Float(pix[i10 + 1]) * w10 + Float(pix[i01 + 1]) * w01 + Float(pix[i11 + 1]) * w11
            let b = Float(pix[i00 + 2]) * w00 + Float(pix[i10 + 2]) * w10 + Float(pix[i01 + 2]) * w01 + Float(pix[i11 + 2]) * w11
            return SIMD3<Float>(r, g, b)
        }

        // Pass 1: Winner-take-all per-texel best keyframe selection (exact CV homography rectification, ZERO ghosting!)
        let totalTexels = texW * texH
        var bestKfIdx = [Int](repeating: -1, count: totalTexels)
        var bestRGB = [SIMD3<Float>](repeating: .zero, count: totalTexels)
        var winCounts = [Int](repeating: 0, count: prepared.count)
        let invW = 1.0 / Float(texW)
        let invH = 1.0 / Float(texH)

        for py in 0..<texH {
            let t = (Float(py) + 0.5) * invH
            let rowOrigin = tl + vVec * t
            for px in 0..<texW {
                let s = (Float(px) + 0.5) * invW
                let pW = rowOrigin + uVec * s

                var topScore: Float = -1
                var topIdx: Int = -1
                var topU: Float = 0
                var topV: Float = 0

                for (kIdx, item) in prepared.enumerated() {
                    let pCam = item.viewMat * SIMD4<Float>(pW.x, pW.y, pW.z, 1.0)
                    let z = -pCam.z
                    if z <= 0.08 || z > 6.5 { continue }

                    let u = item.fx * (pCam.x / z) + item.cx
                    let v = item.cy - item.fy * (pCam.y / z)
                    if u < 1.0 || u >= item.imgW - 2.0 || v < 1.0 || v >= item.imgH - 2.0 { continue }

                    // Physically grounded sensor depth tolerance: 2*sigma(z) ~ max(5.5cm, 4.5% of distance)
                    let sensorTol = min(max(0.055, 0.045 * z), max(depthToleranceMeters, 0.08))
                    var depthFactor: Float = 1.0
                    if let dArr = item.kf.depthMeters, item.kf.depthWidth > 0, item.kf.depthHeight > 0 {
                        let du = min(item.kf.depthWidth - 1, max(0, Int((u / item.imgW) * Float(item.kf.depthWidth))))
                        let dv = min(item.kf.depthHeight - 1, max(0, Int((v / item.imgH) * Float(item.kf.depthHeight))))
                        let measuredZ = dArr[dv * item.kf.depthWidth + du]
                        if measuredZ.isFinite && measuredZ > 0.10 {
                            let dz = abs(measuredZ - z)
                            if dz > sensorTol { continue }
                            depthFactor = 1.0 / (1.0 + dz * 12.0)
                        }
                    }

                    let toCam = item.camPos - pW
                    let dist = max(0.15, simd_length(toCam))
                    let facing = simd_dot(normal, toCam / dist)
                    if facing <= 0.25 { continue }

                    let edgeX = min(u, item.imgW - 1.0 - u) / (item.imgW * 0.5)
                    let edgeY = min(v, item.imgH - 1.0 - v) / (item.imgH * 0.5)
                    let frameW = max(0.05, min(1.0, min(edgeX, edgeY) * 2.5))
                    let f2 = facing * facing
                    let score = (f2 * f2) * frameW * depthFactor / (dist * dist)

                    if score > topScore {
                        topScore = score
                        topIdx = kIdx
                        topU = u
                        topV = v
                    }
                }

                if topIdx >= 0 {
                    let cell = py * texW + px
                    bestKfIdx[cell] = topIdx
                    bestRGB[cell] = sampleBilinear(prepared[topIdx].kf, u: topU, v: topV)
                    winCounts[topIdx] += 1
                }
            }
        }

        let validTexels = winCounts.reduce(0, +)
        guard Float(validTexels) / Float(totalTexels) >= 0.08 else {
            return nil
        }

        // Pass 2: Seamless multi-view exposure gain alignment against the face's dominant primary keyframe!
        // When a wide cabinet requires multiple stitched close-up frames, match each secondary frame's brightness/WB.
        let primaryIdx = winCounts.enumerated().max(by: { $0.element < $1.element })?.offset ?? 0
        var gains = [SIMD3<Float>](repeating: SIMD3<Float>(1, 1, 1), count: prepared.count)

        if prepared.count > 1 {
            let primary = prepared[primaryIdx]
            for (kIdx, sec) in prepared.enumerated() where kIdx != primaryIdx && winCounts[kIdx] > 0 {
                var sumPrimary = SIMD3<Float>.zero
                var sumSec = SIMD3<Float>.zero
                var overlapCount = 0
                // Stride-4 sample across the face to compute stable overlap gain ratio
                for py in stride(from: 0, to: texH, by: 4) {
                    let t = (Float(py) + 0.5) * invH
                    let rowOrigin = tl + vVec * t
                    for px in stride(from: 0, to: texW, by: 4) {
                        let s = (Float(px) + 0.5) * invW
                        let pW = rowOrigin + uVec * s
                        let p1 = primary.viewMat * SIMD4<Float>(pW.x, pW.y, pW.z, 1.0)
                        let p2 = sec.viewMat * SIMD4<Float>(pW.x, pW.y, pW.z, 1.0)
                        let z1 = -p1.z, z2 = -p2.z
                        guard z1 > 0.1, z2 > 0.1 else { continue }
                        let u1 = primary.fx * (p1.x / z1) + primary.cx
                        let v1 = primary.cy - primary.fy * (p1.y / z1)
                        let u2 = sec.fx * (p2.x / z2) + sec.cx
                        let v2 = sec.cy - sec.fy * (p2.y / z2)
                        if u1 >= 2 && u1 < primary.imgW - 3 && v1 >= 2 && v1 < primary.imgH - 3
                            && u2 >= 2 && u2 < sec.imgW - 3 && v2 >= 2 && v2 < sec.imgH - 3
                        {
                            sumPrimary += sampleBilinear(primary.kf, u: u1, v: v1)
                            sumSec += sampleBilinear(sec.kf, u: u2, v: v2)
                            overlapCount += 1
                        }
                    }
                }
                if overlapCount >= 16 {
                    let gR = max(0.75, min(1.35, (sumPrimary.x + 1.0) / (sumSec.x + 1.0)))
                    let gG = max(0.75, min(1.35, (sumPrimary.y + 1.0) / (sumSec.y + 1.0)))
                    let gB = max(0.75, min(1.35, (sumPrimary.z + 1.0) / (sumSec.z + 1.0)))
                    gains[kIdx] = SIMD3<Float>(gR, gG, gB)
                }
            }
        }

        // Pass 3: Write gain-leveled crisp pixels into output RGBA buffer
        var outRGBA = renderImageToRGBA(fallbackImage, width: texW, height: texH)
        for cell in 0..<totalTexels {
            let kIdx = bestKfIdx[cell]
            guard kIdx >= 0 else { continue }
            let col = bestRGB[cell] * gains[kIdx]
            let outIdx = cell * 4
            outRGBA[outIdx] = UInt8(min(255, max(0, Int(col.x))))
            outRGBA[outIdx + 1] = UInt8(min(255, max(0, Int(col.y))))
            outRGBA[outIdx + 2] = UInt8(min(255, max(0, Int(col.z))))
            outRGBA[outIdx + 3] = 255
        }
        return makeUIImage(fromRGBA: outRGBA, width: texW, height: texH)
    }

    private static func renderImageToRGBA(_ image: UIImage, width: Int, height: Int) -> [UInt8] {
        var rgba = [UInt8](repeating: 45, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        rgba.withUnsafeMutableBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress,
                let ctx = CGContext(
                    data: ptr,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                ),
                let cg = image.cgImage
            else { return }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return rgba
    }

    private static func renderImageToRGBA(_ image: UIImage, size: Int) -> [UInt8] {
        renderImageToRGBA(image, width: size, height: size)
    }

    private static func makeUIImage(fromRGBA rgba: [UInt8], width: Int, height: Int) -> UIImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
            let cg = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            )
        else { return nil }
        return UIImage(cgImage: cg)
    }

    private static func makeWireframeBoxNode(width: Float, height: Float, depth: Float) -> SCNNode {
        let hx = width * 0.502
        let hy = height * 0.502
        let hz = depth * 0.502
        let corners: [SCNVector3] = [
            SCNVector3(-hx, -hy, -hz), SCNVector3(hx, -hy, -hz), SCNVector3(hx, hy, -hz), SCNVector3(-hx, hy, -hz),
            SCNVector3(-hx, -hy, hz), SCNVector3(hx, -hy, hz), SCNVector3(hx, hy, hz), SCNVector3(-hx, hy, hz),
        ]
        let indices: [UInt16] = [
            0, 1, 1, 2, 2, 3, 3, 0,
            4, 5, 5, 6, 6, 7, 7, 4,
            0, 4, 1, 5, 2, 6, 3, 7,
        ]
        let src = SCNGeometrySource(vertices: corners)
        let elem = SCNGeometryElement(indices: indices, primitiveType: .line)
        let geom = SCNGeometry(sources: [src], elements: [elem])
        let mat = SCNMaterial()
        mat.diffuse.contents = UIColor(red: 0.20, green: 0.98, blue: 0.58, alpha: 1.0)
        mat.lightingModel = .constant
        geom.materials = [mat]
        return SCNNode(geometry: geom)
    }

    private static func makeContourLinesNode(segments: [(SIMD3<Float>, SIMD3<Float>)]) -> SCNNode {
        var verts: [SCNVector3] = []
        verts.reserveCapacity(segments.count * 2)
        var indices: [UInt32] = []
        indices.reserveCapacity(segments.count * 2)
        for (a, b) in segments {
            indices.append(UInt32(verts.count))
            verts.append(SCNVector3(a.x, a.y, a.z))
            indices.append(UInt32(verts.count))
            verts.append(SCNVector3(b.x, b.y, b.z))
        }
        let src = SCNGeometrySource(vertices: verts)
        let elem = SCNGeometryElement(indices: indices, primitiveType: .line)
        let geom = SCNGeometry(sources: [src], elements: [elem])
        let mat = SCNMaterial()
        mat.diffuse.contents = UIColor(red: 0.35, green: 0.92, blue: 1.0, alpha: 0.50)
        mat.lightingModel = .constant
        geom.materials = [mat]
        return SCNNode(geometry: geom)
    }

    private static func tintOpticalOverlay(image: UIImage, kind: SurfaceOpticalKind) -> UIImage {
        let size = image.size
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            image.draw(in: CGRect(origin: .zero, size: size))
            let tint =
                kind == .mirror
                ? UIColor(red: 0.40, green: 0.90, blue: 1.0, alpha: 0.22)
                : UIColor(red: 0.30, green: 0.78, blue: 1.0, alpha: 0.26)
            tint.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))

            // Subtle diagonal sheen lines
            UIColor.white.withAlphaComponent(0.32).setStroke()
            let path = UIBezierPath()
            path.lineWidth = max(2.0, size.width * 0.015)
            path.move(to: CGPoint(x: size.width * 0.15, y: size.height * 0.85))
            path.addLine(to: CGPoint(x: size.width * 0.85, y: size.height * 0.15))
            path.move(to: CGPoint(x: size.width * 0.35, y: size.height * 0.90))
            path.addLine(to: CGPoint(x: size.width * 0.90, y: size.height * 0.35))
            path.stroke()
        }
    }

    private static func makeProceduralFaceTexture(
        label: String,
        subtitle: String,
        observed: Bool,
        opticalKind: SurfaceOpticalKind
    ) -> UIImage {
        let side: CGFloat = 256
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side))
        return renderer.image { ctx in
            let rect = CGRect(x: 0, y: 0, width: side, height: side)
            let bg: UIColor
            if opticalKind == .mirror {
                bg = UIColor(red: 0.16, green: 0.32, blue: 0.38, alpha: 1.0)
            } else if opticalKind == .glassWindow {
                bg = UIColor(red: 0.14, green: 0.28, blue: 0.42, alpha: 1.0)
            } else if observed {
                bg = UIColor(red: 0.22, green: 0.28, blue: 0.30, alpha: 1.0)
            } else {
                bg = UIColor(red: 0.19, green: 0.21, blue: 0.25, alpha: 1.0)
            }
            bg.setFill()
            ctx.fill(rect)

            // Architectural diagonal hatch lines
            UIColor.white.withAlphaComponent(0.11).setStroke()
            let hatch = UIBezierPath()
            hatch.lineWidth = 2.0
            for step in stride(from: -side, through: side * 2, by: 24) {
                hatch.move(to: CGPoint(x: step, y: side))
                hatch.addLine(to: CGPoint(x: step + side, y: 0))
            }
            hatch.stroke()

            // Crisp border
            UIColor.white.withAlphaComponent(0.32).setStroke()
            let border = UIBezierPath(rect: rect.insetBy(dx: 4, dy: 4))
            border.lineWidth = 4
            border.stroke()

            // Centered face title & status
            let pStyle = NSMutableParagraphStyle()
            pStyle.alignment = .center
            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.boldSystemFont(ofSize: 32),
                .foregroundColor: UIColor.white.withAlphaComponent(0.92),
                .paragraphStyle: pStyle,
            ]
            (label as NSString).draw(in: CGRect(x: 12, y: side * 0.36, width: side - 24, height: 42), withAttributes: titleAttrs)

            if !subtitle.isEmpty {
                let subAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.monospacedSystemFont(ofSize: 16, weight: .medium),
                    .foregroundColor: UIColor(red: 0.85, green: 0.90, blue: 0.98, alpha: 0.78),
                    .paragraphStyle: pStyle,
                ]
                (subtitle as NSString).draw(in: CGRect(x: 12, y: side * 0.56, width: side - 24, height: 28), withAttributes: subAttrs)
            }
        }
    }

    private static func chineseLabel(for face: PrimitiveFace) -> String {
        switch face {
        case .frontPosZ: return "正面"
        case .backNegZ: return "背面"
        case .leftNegX: return "左侧面"
        case .rightPosX: return "右侧面"
        case .topPosY: return "顶面"
        case .bottomNegY: return "底面"
        }
    }
}
