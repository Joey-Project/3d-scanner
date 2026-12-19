import CoreImage
import Foundation
import RoomTwinCore
import SceneKit
import UIKit
import simd

/// Compact multi-view RGB keyframe cached during scanning for real perspective-corrected face texture baking.
public struct CameraTextureKeyframe: @unchecked Sendable {
    public let image: CGImage
    public let cameraTransform: simd_float4x4
    /// Scaled intrinsics matching `image.width` x `image.height`.
    public let intrinsics: simd_float3x3
    public let timestamp: Double

    public var cameraWorldPosition: SIMD3<Float> {
        SIMD3<Float>(cameraTransform.columns.3.x, cameraTransform.columns.3.y, cameraTransform.columns.3.z)
    }
}

public struct BakedObjectTextures: @unchecked Sendable {
    public var faceImages: [PrimitiveFace: UIImage]
    public var observedFaces: Set<PrimitiveFace>

    public init(faceImages: [PrimitiveFace: UIImage] = [:], observedFaces: Set<PrimitiveFace> = []) {
        self.faceImages = faceImages
        self.observedFaces = observedFaces
    }
}

/// Bakes perspective-corrected real camera RGB textures onto each observed face of a scanned 3D object
/// (using CoreImage `CIPerspectiveCorrection`) and generates crisp labeled architectural textures
/// for unobserved faces so every side is immediately distinguishable in 3D preview and `.usdz` export.
public enum SurfaceTextureBaker {
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    /// Downscales a live ARKit `CVPixelBuffer` into a compact `640px` `CameraTextureKeyframe`.
    public static func makeKeyframe(
        pixelBuffer: CVPixelBuffer,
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

        let sx = Float(dstW) / Float(srcW)
        let sy = Float(dstH) / Float(srcH)
        var scaledK = intrinsics
        scaledK.columns.0.x *= sx
        scaledK.columns.2.x *= sx
        scaledK.columns.1.y *= sy
        scaledK.columns.2.y *= sy

        return CameraTextureKeyframe(
            image: cg,
            cameraTransform: cameraTransform,
            intrinsics: scaledK,
            timestamp: timestamp
        )
    }

    /// Bakes all 6 faces (or front/back for Planar) from cached multi-angle RGB keyframes.
    public static func bakeTextures(
        shape: FittedShapeState,
        primitive: PrimitiveBoxState,
        opticalKind: SurfaceOpticalKind,
        keyframes: [CameraTextureKeyframe]
    ) -> BakedObjectTextures {
        var result = BakedObjectTextures()

        if shape.detectedKind == .planar {
            let c = SIMD3<Float>(Float(shape.centerX), Float(shape.centerY), Float(shape.centerZ))
            let u = simd_normalize(shape.planeAxisUWorld)
            let v = simd_normalize(shape.planeAxisVWorld)
            let n = simd_normalize(shape.planeNormalWorld)
            let hw = Float(max(0.05, shape.planeWidthMeters * 0.5))
            let hh = Float(max(0.05, shape.planeHeightMeters * 0.5))

            let corners = (
                tl: c - u * hw + v * hh,
                tr: c + u * hw + v * hh,
                br: c + u * hw - v * hh,
                bl: c - u * hw - v * hh
            )
            if let photo = warpBestFacePhoto(center: c, normal: n, corners: corners, keyframes: keyframes, outputSize: 512) {
                result.faceImages[.frontPosZ] =
                    opticalKind.rejectsInteriorDepth
                    ? tintOpticalOverlay(image: photo, kind: opticalKind)
                    : photo
                result.observedFaces.insert(.frontPosZ)
            } else {
                result.faceImages[.frontPosZ] = makeProceduralFaceTexture(
                    label: opticalKind.rejectsInteriorDepth ? opticalKind.displayName : "正面",
                    subtitle: "单面扫描",
                    observed: false,
                    opticalKind: opticalKind
                )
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

        // Box / Cylinder / Freeform: compute 6 oriented world face quads from primitive pose!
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

        let faceSpecs:
            [(
                face: PrimitiveFace, center: SIMD3<Float>, normal: SIMD3<Float>, tl: SIMD3<Float>, tr: SIMD3<Float>, br: SIMD3<Float>,
                bl: SIMD3<Float>
            )] = [
                (
                    .frontPosZ, worldPt(0, 0, hz), axZ, worldPt(-hx, hy, hz), worldPt(hx, hy, hz), worldPt(hx, -hy, hz),
                    worldPt(-hx, -hy, hz)
                ),
                (
                    .backNegZ, worldPt(0, 0, -hz), -axZ, worldPt(hx, hy, -hz), worldPt(-hx, hy, -hz), worldPt(-hx, -hy, -hz),
                    worldPt(hx, -hy, -hz)
                ),
                (
                    .rightPosX, worldPt(hx, 0, 0), axX, worldPt(hx, hy, hz), worldPt(hx, hy, -hz), worldPt(hx, -hy, -hz),
                    worldPt(hx, -hy, hz)
                ),
                (
                    .leftNegX, worldPt(-hx, 0, 0), -axX, worldPt(-hx, hy, -hz), worldPt(-hx, hy, hz), worldPt(-hx, -hy, hz),
                    worldPt(-hx, -hy, -hz)
                ),
                (.topPosY, worldPt(0, hy, 0), axY, worldPt(-hx, hy, -hz), worldPt(hx, hy, -hz), worldPt(hx, hy, hz), worldPt(-hx, hy, hz)),
                (
                    .bottomNegY, worldPt(0, -hy, 0), -axY, worldPt(-hx, -hy, hz), worldPt(hx, -hy, hz), worldPt(hx, -hy, -hz),
                    worldPt(-hx, -hy, -hz)
                ),
            ]

        for spec in faceSpecs {
            let faceState = primitive.faces.first { $0.face == spec.face }
            let isLikelyVisible = (spec.face != .bottomNegY)
            if isLikelyVisible,
                let photo = warpBestFacePhoto(
                    center: spec.center,
                    normal: spec.normal,
                    corners: (spec.tl, spec.tr, spec.br, spec.bl),
                    keyframes: keyframes,
                    outputSize: 384
                )
            {
                result.faceImages[spec.face] =
                    opticalKind.rejectsInteriorDepth
                    ? tintOpticalOverlay(image: photo, kind: opticalKind)
                    : photo
                result.observedFaces.insert(spec.face)
            } else {
                let subtitle: String
                if faceState?.hypothesis == .unboundedUnknown {
                    subtitle = "未知面"
                } else if spec.face == .bottomNegY {
                    subtitle = "贴地底面"
                } else {
                    subtitle = "未拍到 · 外推"
                }
                result.faceImages[spec.face] = makeProceduralFaceTexture(
                    label: chineseLabel(for: spec.face),
                    subtitle: subtitle,
                    observed: false,
                    opticalKind: opticalKind
                )
            }
        }
        return result
    }

    /// Builds a textured `SCNScene` for both the interactive 3D preview and `.usdz` export.
    public static func buildTexturedScene(
        shape: FittedShapeState,
        primitive: PrimitiveBoxState,
        textures: BakedObjectTextures,
        opticalKind: SurfaceOpticalKind,
        showWireframeEdges: Bool = true
    ) -> SCNScene {
        let scene = SCNScene()

        let w = CGFloat(max(0.03, shape.detectedKind == .planar ? shape.planeWidthMeters : primitive.widthMeters))
        let h = CGFloat(max(0.03, shape.detectedKind == .planar ? shape.planeHeightMeters : primitive.heightMeters))
        let d = CGFloat(
            shape.detectedKind == .planar
                ? max(0.014, shape.depthObserved ? primitive.depthMeters : 0.014)
                : max(0.03, primitive.depthMeters)
        )

        func makeMat(for face: PrimitiveFace) -> SCNMaterial {
            let mat = SCNMaterial()
            mat.lightingModel = .physicallyBased
            mat.diffuse.contents =
                textures.faceImages[face]
                ?? makeProceduralFaceTexture(label: chineseLabel(for: face), subtitle: "", observed: false, opticalKind: opticalKind)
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
                mat.metalness.contents = 0.04
                mat.roughness.contents = 0.78
            }
            return mat
        }

        let modelNode: SCNNode
        if shape.detectedKind == .cylinder {
            let radius = CGFloat(max(0.02, shape.cylinderRadiusMeters > 0 ? shape.cylinderRadiusMeters : primitive.widthMeters * 0.5))
            let cyl = SCNCylinder(radius: radius, height: h)
            cyl.radialSegmentCount = 36
            // SCNCylinder material order: [side, top, bottom]
            cyl.materials = [makeMat(for: .frontPosZ), makeMat(for: .topPosY), makeMat(for: .bottomNegY)]
            modelNode = SCNNode(geometry: cyl)
        } else {
            let box = SCNBox(width: w, height: h, length: d, chamferRadius: min(w, h, d) * 0.012)
            // SCNBox material order: [+Z Front, +X Right, -Z Back, -X Left, +Y Top, -Y Bottom]
            box.materials = [
                makeMat(for: .frontPosZ),
                makeMat(for: .rightPosX),
                makeMat(for: .backNegZ),
                makeMat(for: .leftNegX),
                makeMat(for: .topPosY),
                makeMat(for: .bottomNegY),
            ]
            modelNode = SCNNode(geometry: box)
        }
        scene.rootNode.addChildNode(modelNode)

        if showWireframeEdges && shape.detectedKind != .cylinder {
            let edgeBox = SCNBox(width: w * 1.003, height: h * 1.003, length: d * 1.003, chamferRadius: 0)
            let edgeMat = SCNMaterial()
            edgeMat.diffuse.contents = UIColor(red: 0.20, green: 0.96, blue: 0.62, alpha: 0.55)
            edgeMat.fillMode = .lines
            edgeMat.lightingModel = .constant
            edgeBox.materials = [edgeMat]
            scene.rootNode.addChildNode(SCNNode(geometry: edgeBox))
        }

        // Studio 3-point soft lighting so textured faces look natural and crisp
        let keyLight = SCNLight()
        keyLight.type = .directional
        keyLight.intensity = 950
        let keyNode = SCNNode()
        keyNode.light = keyLight
        keyNode.eulerAngles = SCNVector3(-Float.pi / 4.0, Float.pi / 5.0, 0)
        scene.rootNode.addChildNode(keyNode)

        let fillLight = SCNLight()
        fillLight.type = .ambient
        fillLight.intensity = 520
        fillLight.color = UIColor(white: 0.96, alpha: 1.0)
        let fillNode = SCNNode()
        fillNode.light = fillLight
        scene.rootNode.addChildNode(fillNode)

        return scene
    }

    public static func exportTexturedUSDZ(scene: SCNScene, name: String) -> URL? {
        let safe = name.replacingOccurrences(of: "/", with: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("RoomTwin_\(safe.isEmpty ? "Object" : safe).usdz")
        try? FileManager.default.removeItem(at: url)
        let ok = scene.write(to: url, options: nil, delegate: nil, progressHandler: nil)
        return ok ? url : nil
    }

    // MARK: - Perspective Warping Helpers

    private static func warpBestFacePhoto(
        center: SIMD3<Float>,
        normal: SIMD3<Float>,
        corners: (tl: SIMD3<Float>, tr: SIMD3<Float>, br: SIMD3<Float>, bl: SIMD3<Float>),
        keyframes: [CameraTextureKeyframe],
        outputSize: Int
    ) -> UIImage? {
        guard !keyframes.isEmpty else { return nil }

        struct Candidate {
            let kf: CameraTextureKeyframe
            let tl: CGPoint
            let tr: CGPoint
            let br: CGPoint
            let bl: CGPoint
            let score: Float
        }

        var best: Candidate?
        for kf in keyframes {
            let toCam = kf.cameraWorldPosition - center
            let dist = simd_length(toCam)
            guard dist > 0.12 else { continue }
            let facing = simd_dot(normal, toCam / dist)
            guard facing > 0.25 else { continue }

            let viewMat = simd_inverse(kf.cameraTransform)
            let imgW = Float(kf.image.width)
            let imgH = Float(kf.image.height)

            func projectToCI(_ pW: SIMD3<Float>) -> CGPoint? {
                let pCam = viewMat * SIMD4<Float>(pW.x, pW.y, pW.z, 1.0)
                let z = -pCam.z
                guard z > 0.08 else { return nil }
                let u = kf.intrinsics.columns.0.x * (pCam.x / z) + kf.intrinsics.columns.2.x
                let v = kf.intrinsics.columns.2.y - kf.intrinsics.columns.1.y * (pCam.y / z)
                // Allow slight margin near image borders when face is large
                guard u >= -imgW * 0.15, u <= imgW * 1.15, v >= -imgH * 0.15, v <= imgH * 1.15 else {
                    return nil
                }
                let clampedU = max(0, min(imgW - 1, u))
                let clampedV = max(0, min(imgH - 1, v))
                return CGPoint(x: CGFloat(clampedU), y: CGFloat(imgH - clampedV))
            }

            guard let tl = projectToCI(corners.tl),
                let tr = projectToCI(corners.tr),
                let br = projectToCI(corners.br),
                let bl = projectToCI(corners.bl)
            else { continue }

            // Compute projected quad area (shoelace) so tiny grazing slivers aren't preferred over crisp front views
            let area =
                abs(
                    (tl.x * tr.y - tr.x * tl.y) + (tr.x * br.y - br.x * tr.y) + (br.x * bl.y - bl.x * br.y)
                        + (bl.x * tl.y - tl.x * bl.y)) * 0.5
            guard area > 600.0 else { continue }

            let score = facing * Float(sqrt(area))
            if best == nil || score > best!.score {
                best = Candidate(kf: kf, tl: tl, tr: tr, br: br, bl: bl, score: score)
            }
        }

        guard let pick = best else { return nil }
        let ciInput = CIImage(cgImage: pick.kf.image)
        guard let filter = CIFilter(name: "CIPerspectiveCorrection") else { return nil }
        filter.setValue(ciInput, forKey: kCIInputImageKey)
        filter.setValue(CIVector(cgPoint: pick.tl), forKey: "inputTopLeft")
        filter.setValue(CIVector(cgPoint: pick.tr), forKey: "inputTopRight")
        filter.setValue(CIVector(cgPoint: pick.br), forKey: "inputBottomRight")
        filter.setValue(CIVector(cgPoint: pick.bl), forKey: "inputBottomLeft")

        guard let warped = filter.outputImage, warped.extent.width > 8, warped.extent.height > 8 else { return nil }
        let sx = CGFloat(outputSize) / warped.extent.width
        let sy = CGFloat(outputSize) / warped.extent.height
        let normalized =
            warped
            .transformed(by: CGAffineTransform(translationX: -warped.extent.origin.x, y: -warped.extent.origin.y))
            .transformed(by: CGAffineTransform(scaleX: sx, y: sy))

        guard let cgOut = ciContext.createCGImage(normalized, from: CGRect(x: 0, y: 0, width: outputSize, height: outputSize)) else {
            return nil
        }
        return UIImage(cgImage: cgOut)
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
