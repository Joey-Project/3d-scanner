import ARKit
import CoreImage
import Foundation
import RoomTwinCore
import Vision
import simd

public struct DetectedReferenceQuad: Sendable {
    /// Four corners in Vision-normalized image coordinates (topLeft, topRight, bottomRight, bottomLeft).
    public var cornersNormalizedUI: [CGPoint]
    /// Best matched 3D long-edge endpoints in world space.
    public var longEdgeWorldA: SIMD3<Double>
    public var longEdgeWorldB: SIMD3<Double>
    public var confidence: Float
    public var detectedAspectRatio: Double
}

/// Shadow-resistant automatic sub-pixel reference quad detector for A4 paper, ISO cards,
/// printed AprilTag borders, and rectangular rulers using CoreImage shadow-normalization + Vision GPU detection.
public enum VisualReferenceDetector {
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    /// Detects the strongest rectangular calibration target matching `tool`'s expected aspect ratio
    /// under variable illumination or cast user shadows.
    public static func detectBestQuad(
        in frame: ARFrame,
        tool: CalibrationTargetRecord,
        viewportSize: CGSize
    ) -> DetectedReferenceQuad? {
        let pb = frame.capturedImage

        // Shadow-invariant contrast lift: equalize cast shadows before rectangle detection.
        let ciIn = CIImage(cvPixelBuffer: pb)
        let lifted: CIImage
        if let filter = CIFilter(name: "CIHighlightShadowAdjust") {
            filter.setValue(ciIn, forKey: kCIInputImageKey)
            filter.setValue(0.85, forKey: "inputShadowAmount")
            filter.setValue(1.0, forKey: "inputHighlightAmount")
            lifted = filter.outputImage ?? ciIn
        } else {
            lifted = ciIn
        }

        let request = VNDetectRectanglesRequest()
        request.maximumObservations = 6
        request.minimumConfidence = 0.55
        request.minimumSize = 0.08
        request.quadratureTolerance = 35.0

        // Constrain aspect ratio when tool has both nominal length & secondary width (e.g. A4, ISO card, AprilTag).
        if let sec = tool.secondaryLengthMeters, sec > 0.005, tool.measuredLengthMeters > 0.005 {
            let shortSide = min(tool.measuredLengthMeters, sec)
            let longSide = max(tool.measuredLengthMeters, sec)
            let expectedAspect = Float(shortSide / longSide)
            request.minimumAspectRatio = max(0.15, expectedAspect * 0.72)
            request.maximumAspectRatio = min(1.0, expectedAspect * 1.32)
        } else {
            request.minimumAspectRatio = 0.12
            request.maximumAspectRatio = 1.0
        }

        let handler = VNImageRequestHandler(ciImage: lifted, orientation: .right, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }

        guard let results = request.results, !results.isEmpty else { return nil }
        guard let depthMap = frame.sceneDepth?.depthMap else { return nil }

        // Forward displayTransform maps landscape-right sensor normalized coords -> portrait viewport UI normalized coords.
        let dispForward = frame.displayTransform(for: .portrait, viewportSize: viewportSize)
        let intrinsics = frame.camera.intrinsics
        let imgRes = frame.camera.imageResolution

        CVPixelBufferLockBaseAddress(depthMap, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }
        guard let dBase = CVPixelBufferGetBaseAddress(depthMap) else { return nil }
        let dW = CVPixelBufferGetWidth(depthMap)
        let dH = CVPixelBufferGetHeight(depthMap)
        let dRow = CVPixelBufferGetBytesPerRow(depthMap)

        // Vision runs with `.right` orientation (90° CW from landscape-right sensor image) and bottom-left origin:
        // Portrait top-left (px, py) = (vx, 1 - vy); inverse 90° CW into landscape sensor top-left is (sx = py, sy = 1 - px) = (1 - vy, 1 - vx).
        func visionPointToSensor(_ vPt: CGPoint) -> CGPoint {
            CGPoint(x: 1.0 - vPt.y, y: 1.0 - vPt.x)
        }

        func unprojectSensorNorm(_ sensorPt: CGPoint) -> SIMD3<Double>? {
            guard sensorPt.x >= 0, sensorPt.x <= 1, sensorPt.y >= 0, sensorPt.y <= 1 else { return nil }
            let px = min(dW - 1, max(0, Int(sensorPt.x * CGFloat(dW))))
            let py = min(dH - 1, max(0, Int(sensorPt.y * CGFloat(dH))))
            let z = dBase.advanced(by: py * dRow).assumingMemoryBound(to: Float.self)[px]
            guard z.isFinite, z >= 0.18, z <= 3.5 else { return nil }
            let u = Float(sensorPt.x * imgRes.width)
            let v = Float(sensorPt.y * imgRes.height)
            let xCam = (u - intrinsics.columns.2.x) * z / intrinsics.columns.0.x
            let yCam = -(v - intrinsics.columns.2.y) * z / intrinsics.columns.1.y
            let pW = frame.camera.transform * SIMD4<Float>(xCam, yCam, -z, 1.0)
            return SIMD3<Double>(Double(pW.x), Double(pW.y), Double(pW.z))
        }

        for obs in results.sorted(by: { $0.confidence > $1.confidence }) {
            let sTL = visionPointToSensor(obs.topLeft)
            let sTR = visionPointToSensor(obs.topRight)
            let sBR = visionPointToSensor(obs.bottomRight)
            let sBL = visionPointToSensor(obs.bottomLeft)

            guard let wTL = unprojectSensorNorm(sTL),
                let wTR = unprojectSensorNorm(sTR),
                let wBR = unprojectSensorNorm(sBR),
                let wBL = unprojectSensorNorm(sBL)
            else {
                continue
            }

            let eTop = simd_distance(wTL, wTR)
            let eBot = simd_distance(wBL, wBR)
            let eLeft = simd_distance(wTL, wBL)
            let eRight = simd_distance(wTR, wBR)
            let avgHoriz = 0.5 * (eTop + eBot)
            let avgVert = 0.5 * (eLeft + eRight)
            guard min(avgHoriz, avgVert) >= 0.025 else { continue }

            let aspect = min(avgHoriz, avgVert) / max(avgHoriz, avgVert)
            let (endA, endB) = avgHoriz >= avgVert ? (wTL, wTR) : (wTL, wBL)
            // Apply ARKit's displayTransform so UI corner pins accurately match viewport cropping!
            let uiCorners = [sTL, sTR, sBR, sBL].map { $0.applying(dispForward) }
            return DetectedReferenceQuad(
                cornersNormalizedUI: uiCorners,
                longEdgeWorldA: endA,
                longEdgeWorldB: endB,
                confidence: obs.confidence,
                detectedAspectRatio: aspect
            )
        }
        return nil
    }
}
