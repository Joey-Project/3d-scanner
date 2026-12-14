import ARKit
import AVFoundation
import CoreImage
import Foundation
import ImageIO
import Metal
import RoomTwinCore
import UniformTypeIdentifiers
import simd

private struct UncheckedPixelBufferBox: @unchecked Sendable {
    let buffer: CVPixelBuffer
}

private struct UncheckedARFrameBox: @unchecked Sendable {
    let frame: ARFrame?
}

private struct UncheckedARSessionBox: @unchecked Sendable {
    let session: ARSession
}

private enum ARSessionAsyncHelper {
    static func captureHighResolutionFrame(sessionBox: UncheckedARSessionBox) async -> (frame: UncheckedARFrameBox, errorMessage: String?) {
        await withCheckedContinuation { continuation in
            sessionBox.session.captureHighResolutionFrame { frame, error in
                continuation.resume(returning: (UncheckedARFrameBox(frame: frame), error?.localizedDescription))
            }
        }
    }
}

public enum CameraAuthorizationState: String, Sendable {
    case unknown
    case authorized
    case denied
    case unavailable
}

@MainActor
public final class ARKitCaptureController: NSObject, ObservableObject, ARSessionDelegate {
    @Published public private(set) var cameraAuthState: CameraAuthorizationState = .unknown
    @Published public private(set) var isRunning = false
    @Published public private(set) var fps: Double = 0
    @Published public private(set) var roiSharpness: Double = 0
    @Published public private(set) var capturedCount: Int = 0
    @Published public private(set) var currentEpochIndex: Int = 1
    @Published public private(set) var lastStatusMessage: String = "Checking camera permission..."
    @Published public private(set) var activeBundleURL: URL?
    @Published public private(set) var latestVerificationSummary: String?
    @Published public var gravityCorrectionMode: Bool = false {
        didSet {
            geometryEngine.setGravityCorrectionMode(gravityCorrectionMode)
            syncGravityRecordToWriter()
        }
    }
    @Published public var manualPitchDegrees: Double = 0 {
        didSet { applyManualGravityOffsets() }
    }
    @Published public var manualRollDegrees: Double = 0 {
        didSet { applyManualGravityOffsets() }
    }

    public let session = ARSession()
    public let geometryEngine = GeometryEngineBridge()
    private let imuRecorder = IMURecorder(maxSamples: 400)
    private let ciContext = CIContext()
    private var writer: ObservationBundleWriter?
    private var sessionId = UUID().uuidString
    private var hasStartedARSessionOnce = false

    private var fpsWindowStart: Double = 0
    private var fpsWindowFrames: Int = 0
    private var frameCounter: Int = 0
    private var currentPixelBuffer: CVPixelBuffer?
    private var latestCameraTransform: simd_float4x4 = matrix_identity_float4x4
    private var latestPortraitViewMatrix: simd_float4x4 = matrix_identity_float4x4
    private var latestProjectionMatrix: simd_float4x4 = matrix_identity_float4x4
    private var latestUVCorners: (SIMD2<Float>, SIMD2<Float>, SIMD2<Float>, SIMD2<Float>) = (
        SIMD2<Float>(0, 1), SIMD2<Float>(1, 1), SIMD2<Float>(0, 0), SIMD2<Float>(1, 0)
    )
    private var latestSensorROIRect: SIMD4<Float> = SIMD4<Float>(0.2, 0.2, 0.8, 0.8)
    private var lastViewportSize: CGSize = CGSize(width: 1179, height: 2556)
    private var targetWorldMatrix: simd_float4x4 = {
        var m = matrix_identity_float4x4
        m.columns.3 = SIMD4<Float>(0, 0, -1.2, 1)
        m.columns.0.x = 0.5
        m.columns.1.y = 0.5
        m.columns.2.z = 0.5
        return m
    }()

    public override init() {
        super.init()
        session.delegate = self
    }

    public func requestCameraPermissionAndStart() async -> DeviceCapabilityProfile {
        guard ARWorldTrackingConfiguration.isSupported else {
            cameraAuthState = .unavailable
            lastStatusMessage = "ARKit unavailable (Simulator / unsupported device)"
            let profile = HardwareCapabilityProbe.runProbe(probeRAWFormats: false)
            prepareNewBundleIfNeeded(capabilityProfile: profile)
            return profile
        }

        let currentStatus = AVCaptureDevice.authorizationStatus(for: .video)
        let granted: Bool
        switch currentStatus {
        case .authorized:
            granted = true
        case .notDetermined:
            lastStatusMessage = "Requesting camera permission..."
            granted = await AVCaptureDevice.requestAccess(for: .video)
        case .denied, .restricted:
            granted = false
        @unknown default:
            granted = false
        }

        guard granted else {
            cameraAuthState = .denied
            lastStatusMessage = "Camera permission denied — enable in Settings"
            return HardwareCapabilityProbe.runProbe(probeRAWFormats: false)
        }

        cameraAuthState = .authorized
        let profile = HardwareCapabilityProbe.runProbe(probeRAWFormats: true)
        startSession(with: profile)
        return profile
    }

    public func startSession(with capabilityProfile: DeviceCapabilityProfile? = nil, resetCoordinateFrame: Bool = false) {
        guard !isRunning else { return }
        guard ARWorldTrackingConfiguration.isSupported else {
            cameraAuthState = .unavailable
            lastStatusMessage = "ARKit unavailable on this device"
            prepareNewBundleIfNeeded(capabilityProfile: capabilityProfile)
            return
        }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            cameraAuthState = .denied
            lastStatusMessage = "Camera permission required"
            return
        }

        prepareNewBundleIfNeeded(capabilityProfile: capabilityProfile)

        let config = ARWorldTrackingConfiguration()
        config.worldAlignment = .gravity
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)
        }
        if !hasStartedARSessionOnce {
            session.run(config, options: [.resetTracking, .removeExistingAnchors])
            hasStartedARSessionOnce = true
        } else if resetCoordinateFrame {
            // Explicitly start a new coordinate-frame session & unverified epoch when resetting tracking.
            sessionId = UUID().uuidString
            currentEpochIndex += 1
            writer?.addAnchorEpoch(
                AnchorEpochRecord(
                    epochId: "epoch-\(currentEpochIndex)",
                    targetId: "scene-anchor",
                    sessionId: sessionId,
                    status: .unverified
                )
            )
            session.run(config, options: [.resetTracking, .removeExistingAnchors])
        } else {
            // Resume without resetting tracking so prior world poses remain coherent in the same session.
            session.run(config)
        }
        imuRecorder.start(hz: 100.0)
        isRunning = true
        lastStatusMessage = "ARKit guided track running (4-DoF gravity locked)"
    }

    public func stopSession() {
        guard isRunning else { return }
        session.pause()
        imuRecorder.stop()
        isRunning = false
        lastStatusMessage = "ARKit paused"
    }

    public func bumpPlacementEpoch() {
        currentEpochIndex += 1
        let epochId = "epoch-\(currentEpochIndex)"
        writer?.addAnchorEpoch(
            AnchorEpochRecord(
                epochId: epochId,
                targetId: "scene-anchor",
                sessionId: sessionId,
                status: .moved
            )
        )
        lastStatusMessage = "Started new Placement Epoch (\(epochId)) — old tags detached"
    }

    public func resetGravityManualCorrection() {
        manualPitchDegrees = 0
        manualRollDegrees = 0
        geometryEngine.resetGravityOffsets()
        syncGravityRecordToWriter()
    }

    public func placeTargetInFrontOfCamera() {
        let camPos = SIMD3<Float>(
            latestCameraTransform.columns.3.x,
            latestCameraTransform.columns.3.y,
            latestCameraTransform.columns.3.z
        )
        let camForward = -SIMD3<Float>(
            latestCameraTransform.columns.2.x,
            latestCameraTransform.columns.2.y,
            latestCameraTransform.columns.2.z
        )
        let pos = camPos + simd_normalize(camForward) * 1.2
        var m = matrix_identity_float4x4
        m.columns.0.x = 0.45
        m.columns.1.y = 0.45
        m.columns.2.z = 0.45
        m.columns.3 = SIMD4<Float>(pos.x, pos.y, pos.z, 1.0)
        targetWorldMatrix = m
        lastStatusMessage = "Placed 3D wireframe target 1.2m ahead"
    }

    @discardableResult
    public func ensureBundleCommitted() -> URL? {
        prepareNewBundleIfNeeded(capabilityProfile: nil)
        guard let writer, let url = activeBundleURL else { return nil }
        do {
            _ = try writer.commit()
            return url
        } catch {
            lastStatusMessage = "Commit error: \(error.localizedDescription)"
            return nil
        }
    }

    public func exportReadableReportJSON() -> URL? {
        guard let bundleURL = ensureBundleCommitted() else { return nil }
        do {
            let jsonText = try ObservationBundleReader(rootURL: bundleURL).dumpManifestJSON()
            let reportURL = bundleURL.deletingLastPathComponent()
                .appendingPathComponent("\(bundleURL.deletingPathExtension().lastPathComponent)-report.json")
            try jsonText.write(to: reportURL, atomically: true, encoding: .utf8)
            lastStatusMessage = "Exported JSON report: \(reportURL.lastPathComponent)"
            return reportURL
        } catch {
            lastStatusMessage = "Export report error: \(error.localizedDescription)"
            return nil
        }
    }

    public func captureKeyframe() {
        guard isRunning else {
            lastStatusMessage = "Start ARKit session before capturing"
            return
        }
        lastStatusMessage = "Capturing high-res frame..."
        let sessionBox = UncheckedARSessionBox(session: self.session)
        let capturedSessionId = self.sessionId
        let capturedEpochIndex = self.currentEpochIndex
        Task { @MainActor [weak self] in
            let result = await ARSessionAsyncHelper.captureHighResolutionFrame(sessionBox: sessionBox)
            guard let self else { return }
            // Discard capture if session or Placement Epoch changed while awaiting high-res frame.
            guard self.sessionId == capturedSessionId, self.currentEpochIndex == capturedEpochIndex else {
                self.lastStatusMessage = "Discarded stale frame across epoch/session change"
                return
            }
            let chosenFrame = result.frame.frame ?? self.session.currentFrame
            if let errMsg = result.errorMessage {
                self.lastStatusMessage = "High-res fallback (\(errMsg))"
            }
            guard let chosenFrame else {
                self.lastStatusMessage = "No frame available"
                return
            }
            self.persistFrame(chosenFrame, sessionId: capturedSessionId, epochId: "epoch-\(capturedEpochIndex)")
        }
    }

    public func appendBayerRAWProbe(_ dngData: Data) {
        prepareNewBundleIfNeeded(capabilityProfile: nil)
        guard let writer else { return }
        do {
            let blob = try writer.writeBlob(data: dngData, kind: "raw_dng", encoding: "bayer-dng", fileExtension: "dng")
            let obs = ObservationRecord(
                id: "raw-\(UUID().uuidString.prefix(8))",
                sessionId: sessionId,
                epochId: "epoch-\(currentEpochIndex)",
                track: .avFoundationPrecision,
                sensorId: "wide_back_raw",
                monotonicTimestampSeconds: ProcessInfo.processInfo.systemUptime,
                focusLOD: .lod0ActiveFocus,
                retentionClass: .e0CoreEvidence,
                rawBlobId: blob.id,
                notes: "S0 Bayer DNG optical probe"
            )
            writer.appendObservation(obs)
            _ = try writer.commit()
            capturedCount += 1
            lastStatusMessage = "Saved Bayer DNG (\(dngData.count / 1024) KB)"
        } catch {
            lastStatusMessage = "RAW save error: \(error.localizedDescription)"
        }
    }

    public func commitAndVerifyCurrentBundle() {
        guard let writer, let url = activeBundleURL else {
            lastStatusMessage = "No active bundle to verify"
            return
        }
        do {
            _ = try writer.commit()
            let report = try ObservationBundleReader(rootURL: url).verifyAll()
            latestVerificationSummary =
                "OK: \(report.observationCount) obs, \(report.blobCount) blobs (\(report.chunkCount) chunks, \(report.totalVerifiedBytes / 1024) KB)"
            lastStatusMessage = "Bundle committed & SHA-256 verified"
        } catch {
            latestVerificationSummary = "VERIFY FAILED: \(error.localizedDescription)"
            lastStatusMessage = "Verification failed"
        }
    }

    public func currentRenderSnapshot(viewportSize: CGSize, renderer: MetalOverlayRenderer?) -> (CVPixelBuffer?, OverlayRenderConfig) {
        if viewportSize.width > 1 && viewportSize.height > 1 {
            lastViewportSize = viewportSize
        }
        let pb = currentPixelBuffer
        if let pb, let renderer, frameCounter % 6 == 0 {
            if let rawScore = renderer.computeROISharpness(pixelBuffer: pb, roiNormalized: latestSensorROIRect) {
                self.roiSharpness = min(100.0, rawScore * 1000.0)
            }
        }

        // ARKit's `.gravity` world is already gravity-aligned along canonical (0, -1, 0),
        // so feed canonical world down into the C++ leveling helper to apply only explicit calibration offsets.
        let levelQ = geometryEngine.computeLevelingQuaternion(measuredGravityDown: SIMD3<Double>(0, -1, 0))
        let levelRot = simd_float4x4(
            simd_quatf(
                ix: Float(levelQ.imag.x),
                iy: Float(levelQ.imag.y),
                iz: Float(levelQ.imag.z),
                r: Float(levelQ.real)
            )
        )
        // Use ARKit's portrait-oriented viewMatrix so 3D wireframe matches the portrait projection & camera image.
        let vp = latestProjectionMatrix * latestPortraitViewMatrix
        let modelMatrix = targetWorldMatrix * levelRot

        let color: SIMD4<Float> =
            gravityCorrectionMode
            ? SIMD4<Float>(0.98, 0.65, 0.12, 1.0)
            : (roiSharpness >= 20.0 ? SIMD4<Float>(0.15, 0.95, 0.55, 1.0) : SIMD4<Float>(0.90, 0.92, 0.96, 0.9))

        let config = OverlayRenderConfig(
            viewProjectionMatrix: vp,
            targetModelMatrix: modelMatrix,
            lineColor: color,
            focusROINormalized: latestSensorROIRect,
            gravityRollRadians: Float(manualRollDegrees * .pi / 180.0),
            toleranceState: roiSharpness >= 20.0 ? 2.0 : 1.0,
            uvCorners: latestUVCorners
        )
        return (pb, config)
    }

    public nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let frameTs = frame.timestamp
        let pbBox = UncheckedPixelBufferBox(buffer: frame.capturedImage)
        let camTransform = frame.camera.transform
        let portraitView = frame.camera.viewMatrix(for: .portrait)
        let defaultSize = CGSize(width: 1179, height: 2556)
        let proj = frame.camera.projectionMatrix(for: .portrait, viewportSize: defaultSize, zNear: 0.05, zFar: 30.0)

        let disp = frame.displayTransform(for: .portrait, viewportSize: defaultSize).inverted()
        let bl = CGPoint(x: 0, y: 1).applying(disp)
        let br = CGPoint(x: 1, y: 1).applying(disp)
        let tl = CGPoint(x: 0, y: 0).applying(disp)
        let tr = CGPoint(x: 1, y: 0).applying(disp)
        let uvs = (
            SIMD2<Float>(Float(bl.x), Float(bl.y)),
            SIMD2<Float>(Float(br.x), Float(br.y)),
            SIMD2<Float>(Float(tl.x), Float(tl.y)),
            SIMD2<Float>(Float(tr.x), Float(tr.y))
        )

        // Transform the displayed portrait 60% Focus-ROI rectangle into sensor pixel-buffer coordinates.
        let roiCorners = [
            CGPoint(x: 0.2, y: 0.2).applying(disp),
            CGPoint(x: 0.8, y: 0.2).applying(disp),
            CGPoint(x: 0.2, y: 0.8).applying(disp),
            CGPoint(x: 0.8, y: 0.8).applying(disp),
        ]
        let minX = Float(max(0.0, min(1.0, roiCorners.map(\.x).min() ?? 0.2)))
        let minY = Float(max(0.0, min(1.0, roiCorners.map(\.y).min() ?? 0.2)))
        let maxX = Float(max(0.0, min(1.0, roiCorners.map(\.x).max() ?? 0.8)))
        let maxY = Float(max(0.0, min(1.0, roiCorners.map(\.y).max() ?? 0.8)))
        let sensorROI = SIMD4<Float>(minX, minY, maxX, maxY)

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.currentPixelBuffer = pbBox.buffer
            self.latestCameraTransform = camTransform
            self.latestPortraitViewMatrix = portraitView
            self.latestProjectionMatrix = proj
            self.latestUVCorners = uvs
            self.latestSensorROIRect = sensorROI
            self.frameCounter += 1
            if self.fpsWindowStart <= 0 || frameTs < self.fpsWindowStart {
                self.fpsWindowStart = frameTs
                self.fpsWindowFrames = 0
            } else {
                self.fpsWindowFrames += 1
                let elapsed = frameTs - self.fpsWindowStart
                if elapsed >= 0.5 {
                    let measured = Double(self.fpsWindowFrames) / elapsed
                    self.fps = min(120.0, max(0.0, measured))
                    self.fpsWindowStart = frameTs
                    self.fpsWindowFrames = 0
                }
            }
        }
    }

    private func prepareNewBundleIfNeeded(capabilityProfile: DeviceCapabilityProfile?) {
        if let writer {
            if let capabilityProfile { writer.setDeviceProfile(capabilityProfile) }
            return
        }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let bundlesDir = docs.appendingPathComponent("RoomTwinBundles", isDirectory: true)
        let bundleId = "s0-\(Int(Date().timeIntervalSince1970))"
        let url = bundlesDir.appendingPathComponent("RoomTwin-\(bundleId).rtbundle", isDirectory: true)
        do {
            let newWriter = try ObservationBundleWriter(rootURL: url, bundleId: bundleId, deviceProfile: capabilityProfile)
            newWriter.addAnchorEpoch(
                AnchorEpochRecord(
                    epochId: "epoch-1",
                    targetId: "scene-anchor",
                    sessionId: sessionId,
                    status: .stationary
                )
            )
            self.writer = newWriter
            self.activeBundleURL = url
        } catch {
            lastStatusMessage = "Bundle init error: \(error.localizedDescription)"
        }
    }

    private func applyManualGravityOffsets() {
        guard gravityCorrectionMode else { return }
        geometryEngine.setGravityManualOffsets(
            pitchRadians: manualPitchDegrees * .pi / 180.0,
            rollRadians: manualRollDegrees * .pi / 180.0
        )
        syncGravityRecordToWriter()
    }

    private func syncGravityRecordToWriter() {
        writer?.setGravityCalibration(
            geometryEngine.gravityCalibrationRecord(note: gravityCorrectionMode ? "manual-gravity-override" : "imu-4dof-lock")
        )
    }

    private func persistFrame(_ frame: ARFrame, sessionId captureSessionId: String, epochId captureEpochId: String) {
        prepareNewBundleIfNeeded(capabilityProfile: nil)
        guard let writer else { return }

        do {
            guard let heifData = encodeHEIF(pixelBuffer: frame.capturedImage, quality: 0.90) else {
                lastStatusMessage = "HEIF encoding failed"
                return
            }
            let imageBlob = try writer.writeBlob(data: heifData, kind: "image_heif", encoding: "heic", fileExtension: "heic")

            var depthBlobId: String?
            if let depthMap = frame.sceneDepth?.depthMap {
                let depthData = encodeDepthPixelBuffer(depthMap)
                let dBlob = try writer.writeBlob(data: depthData, kind: "depth_f32", encoding: "rtbin-f32", fileExtension: "rtbin")
                depthBlobId = dBlob.id
            }

            let (imuSnapshot, _) = imuRecorder.snapshot()
            var imuBlobId: String?
            if !imuSnapshot.isEmpty {
                let imuData = AlignedBinaryBlock.encodeIMUSamples(imuSnapshot)
                let iBlob = try writer.writeBlob(data: imuData, kind: "imu_window", encoding: "rtbin-imu-v1", fileExtension: "rtbin")
                imuBlobId = iBlob.id
            }

            let intrinsicsMat = frame.camera.intrinsics
            let res = frame.camera.imageResolution
            let intrinsics = CameraIntrinsicsRecord(
                fx: Double(intrinsicsMat.columns.0.x),
                fy: Double(intrinsicsMat.columns.1.y),
                cx: Double(intrinsicsMat.columns.2.x),
                cy: Double(intrinsicsMat.columns.2.y),
                width: Int(res.width),
                height: Int(res.height)
            )
            let t = frame.camera.transform
            let q = simd_quatf(t)
            let pose = PoseRecord(
                tx: Double(t.columns.3.x),
                ty: Double(t.columns.3.y),
                tz: Double(t.columns.3.z),
                qx: Double(q.imag.x),
                qy: Double(q.imag.y),
                qz: Double(q.imag.z),
                qw: Double(q.real)
            )

            let obs = ObservationRecord(
                id: "kf-\(capturedCount + 1)",
                sessionId: captureSessionId,
                epochId: captureEpochId,
                track: .arkitGuided,
                sensorId: "wide_back",
                monotonicTimestampSeconds: frame.timestamp,
                exposureDurationSeconds: frame.camera.exposureDuration,
                intrinsics: intrinsics,
                initialPoseWorldFromCamera: pose,
                focusLOD: .lod0ActiveFocus,
                retentionClass: .e0CoreEvidence,
                sharpnessScore: roiSharpness,
                imageBlobId: imageBlob.id,
                depthBlobId: depthBlobId,
                imuBlobId: imuBlobId
            )
            writer.appendObservation(obs)
            _ = try writer.commit()
            capturedCount += 1
            lastStatusMessage = "Captured \(obs.id) (HEIF \(heifData.count / 1024)KB)"
        } catch {
            lastStatusMessage = "Persist error: \(error.localizedDescription)"
        }
    }

    private func encodeHEIF(pixelBuffer: CVPixelBuffer, quality: CGFloat) -> Data? {
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        return ciContext.heifRepresentation(
            of: ciImage,
            format: .RGBA8,
            colorSpace: colorSpace,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: quality]
        )
    }

    private func encodeDepthPixelBuffer(_ depthMap: CVPixelBuffer) -> Data {
        CVPixelBufferLockBaseAddress(depthMap, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }

        let width = CVPixelBufferGetWidth(depthMap)
        let height = CVPixelBufferGetHeight(depthMap)
        let rowBytes = CVPixelBufferGetBytesPerRow(depthMap)
        var values = Array(repeating: Float.nan, count: width * height)

        if let base = CVPixelBufferGetBaseAddress(depthMap) {
            for y in 0..<height {
                let rowPtr = base.advanced(by: y * rowBytes).assumingMemoryBound(to: Float.self)
                for x in 0..<width {
                    values[y * width + x] = rowPtr[x]
                }
            }
        }
        return AlignedBinaryBlock.encodeFloat32Depth(width: width, height: height, values: values)
    }
}
