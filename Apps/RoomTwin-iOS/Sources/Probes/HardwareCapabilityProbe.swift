import ARKit
import AVFoundation
import Metal
import RoomTwinCore
import UIKit

public enum HardwareCapabilityProbe {
    /// Probes camera formats safely. Set `probeRAWFormats = false` while ARKit is running
    /// so we never open competing AVCaptureDeviceInputs during an active ARSession.
    @MainActor
    public static func runProbe(probeRAWFormats: Bool = false) -> DeviceCapabilityProfile {
        let device = MTLCreateSystemDefaultDevice()
        let gpuName = device?.name ?? "Unknown GPU"
        let supportsRT = device?.supportsRaytracing ?? false

        let cameraAuthorized = AVCaptureDevice.authorizationStatus(for: .video) == .authorized

        let discoveryTypes: [AVCaptureDevice.DeviceType] = [
            .builtInWideAngleCamera,
            .builtInUltraWideCamera,
            .builtInTelephotoCamera,
            .builtInLiDARDepthCamera,
            .builtInTrueDepthCamera,
        ]
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: discoveryTypes,
            mediaType: .video,
            position: .unspecified
        )

        var cameraSummaries: [CameraFormatSummary] = []
        for cam in discovery.devices {
            var maxPhotoW = 0
            var maxPhotoH = 0
            var maxVideoW = 0
            var maxVideoH = 0
            var maxFPS = 0.0
            var supportsDepth = false

            for fmt in cam.formats {
                let dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
                if Int(dims.width) * Int(dims.height) > maxVideoW * maxVideoH {
                    maxVideoW = Int(dims.width)
                    maxVideoH = Int(dims.height)
                }
                for photoDim in fmt.supportedMaxPhotoDimensions
                where Int(photoDim.width) * Int(photoDim.height) > maxPhotoW * maxPhotoH {
                    maxPhotoW = Int(photoDim.width)
                    maxPhotoH = Int(photoDim.height)
                }
                for range in fmt.videoSupportedFrameRateRanges {
                    maxFPS = max(maxFPS, range.maxFrameRate)
                }
                if !fmt.supportedDepthDataFormats.isEmpty {
                    supportsDepth = true
                }
            }

            let rawCaps: (bayerRAW: Bool, proRAW: Bool)
            if probeRAWFormats && cameraAuthorized && cam.position == .back && cam.deviceType == .builtInWideAngleCamera {
                rawCaps = probeRawCapabilities(for: cam)
            } else {
                rawCaps = (false, false)
            }
            let minFocus = cam.minimumFocusDistance >= 0 ? Double(cam.minimumFocusDistance) : nil

            cameraSummaries.append(
                CameraFormatSummary(
                    deviceType: cam.deviceType.rawValue,
                    position: positionLabel(cam.position),
                    maxPhotoWidth: maxPhotoW,
                    maxPhotoHeight: maxPhotoH,
                    maxVideoWidth: maxVideoW,
                    maxVideoHeight: maxVideoH,
                    maxFrameRate: maxFPS,
                    supportsDepth: supportsDepth,
                    supportsBayerRAW: rawCaps.bayerRAW,
                    supportsAppleProRAW: rawCaps.proRAW,
                    minFocusDistanceMillimeters: minFocus
                ))
        }

        let multiCamDiscovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: discoveryTypes,
            mediaType: .video,
            position: .unspecified
        )
        let multiCamSupported = AVCaptureMultiCamSession.isMultiCamSupported
        let multiCamSets = multiCamDiscovery.supportedMultiCamDeviceSets.count

        let windowScene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first
        let maxDisplayFPS = windowScene?.screen.maximumFramesPerSecond ?? 60

        return DeviceCapabilityProfile(
            modelIdentifier: deviceModelIdentifier(),
            osVersion: "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)",
            gpuName: gpuName,
            supportsRayTracing: supportsRT,
            supportsARKitSceneDepth: ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth),
            supportsHighResARKitFrame: true,
            supportsMultiCam: multiCamSupported,
            multiCamSetCount: multiCamSets,
            displayMaxFPS: maxDisplayFPS,
            cameras: cameraSummaries,
            probedUTC: ISO8601DateFormatter().string(from: Date())
        )
    }

    private static func probeRawCapabilities(for camera: AVCaptureDevice) -> (bayerRAW: Bool, proRAW: Bool) {
        let session = AVCaptureSession()
        session.beginConfiguration()
        session.sessionPreset = .photo
        guard let input = try? AVCaptureDeviceInput(device: camera),
            session.canAddInput(input)
        else {
            session.commitConfiguration()
            return (false, false)
        }
        session.addInput(input)
        let photoOutput = AVCapturePhotoOutput()
        guard session.canAddOutput(photoOutput) else {
            session.commitConfiguration()
            return (false, false)
        }
        session.addOutput(photoOutput)
        let proRAW = photoOutput.isAppleProRAWSupported
        if proRAW {
            photoOutput.isAppleProRAWEnabled = true
        }
        session.commitConfiguration()
        let bayer = photoOutput.availableRawPhotoPixelFormatTypes.contains {
            !AVCapturePhotoOutput.isAppleProRAWPixelFormat($0)
        }
        return (bayer, proRAW)
    }

    private static func positionLabel(_ pos: AVCaptureDevice.Position) -> String {
        switch pos {
        case .back: return "back"
        case .front: return "front"
        default: return "unspecified"
        }
    }

    private static func deviceModelIdentifier() -> String {
        var sys = utsname()
        uname(&sys)
        return withUnsafePointer(to: &sys.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) {
                String(cString: $0)
            }
        }
    }
}

/// Standalone AVFoundation precision probe (mutually exclusive with ARKit) for S0 Bayer RAW & Torch checks.
/// All AVCaptureSession lifecycle calls run on a dedicated background queue to avoid blocking the main thread.
public final class PrecisionOpticalProbe: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    private let sessionQueue = DispatchQueue(label: "com.roomtwin.opticalprobe", qos: .userInitiated)
    private let lock = NSLock()
    private var session: AVCaptureSession?
    private var photoOutput: AVCapturePhotoOutput?
    private var continuation: CheckedContinuation<Data, Error>?

    public enum ProbeError: Error, LocalizedError {
        case cameraUnavailable
        case rawUnsupported
        case alreadyCapturing
        case captureFailed(String)

        public var errorDescription: String? {
            switch self {
            case .cameraUnavailable: return "Back wide camera unavailable"
            case .rawUnsupported: return "Bayer RAW unsupported on current session configuration"
            case .alreadyCapturing: return "A RAW capture is already in progress"
            case .captureFailed(let msg): return "RAW capture failed: \(msg)"
            }
        }
    }

    public func captureSingleBayerRAW() async throws -> Data {
        // Give ARSession time to release the back camera pipeline cleanly.
        try await Task.sleep(for: .milliseconds(300))

        return try await withCheckedThrowingContinuation { cont in
            sessionQueue.async { [weak self] in
                guard let self else {
                    cont.resume(throwing: ProbeError.captureFailed("Probe released"))
                    return
                }
                self.lock.lock()
                if self.continuation != nil {
                    self.lock.unlock()
                    cont.resume(throwing: ProbeError.alreadyCapturing)
                    return
                }
                self.continuation = cont
                self.lock.unlock()

                do {
                    guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
                        throw ProbeError.cameraUnavailable
                    }
                    let session = AVCaptureSession()
                    session.beginConfiguration()
                    session.sessionPreset = .photo
                    let input = try AVCaptureDeviceInput(device: camera)
                    guard session.canAddInput(input) else {
                        session.commitConfiguration()
                        throw ProbeError.cameraUnavailable
                    }
                    session.addInput(input)

                    let output = AVCapturePhotoOutput()
                    guard session.canAddOutput(output) else {
                        session.commitConfiguration()
                        throw ProbeError.cameraUnavailable
                    }
                    session.addOutput(output)
                    // Match prioritization ceiling before creating settings to avoid NSInvalidArgumentException.
                    output.maxPhotoQualityPrioritization = .balanced
                    if output.isAppleProRAWSupported {
                        output.isAppleProRAWEnabled = true
                    }
                    session.commitConfiguration()

                    let formats = output.availableRawPhotoPixelFormatTypes
                    guard
                        let rawFormat = formats.first(where: {
                            !AVCapturePhotoOutput.isAppleProRAWPixelFormat($0)
                        }) ?? formats.first
                    else {
                        throw ProbeError.rawUnsupported
                    }

                    self.lock.lock()
                    self.session = session
                    self.photoOutput = output
                    self.lock.unlock()

                    session.startRunning()
                    // Allow AE/AF to settle briefly on the background queue.
                    Thread.sleep(forTimeInterval: 0.35)

                    let settings = AVCapturePhotoSettings(rawPixelFormatType: rawFormat)
                    // Pure Bayer RAW strictly requires `.speed`; only Apple ProRAW permits `.balanced`.
                    settings.photoQualityPrioritization = AVCapturePhotoOutput.isAppleProRAWPixelFormat(rawFormat) ? .balanced : .speed
                    output.capturePhoto(with: settings, delegate: self)
                } catch {
                    self.finish(with: .failure(error))
                }
            }
        }
    }

    public func runTorchStepProbe() async throws -> [String] {
        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
            camera.hasTorch
        else {
            throw ProbeError.cameraUnavailable
        }
        defer {
            if (try? camera.lockForConfiguration()) != nil {
                camera.torchMode = .off
                camera.unlockForConfiguration()
            }
        }
        var log: [String] = []
        for level in [Float(0.25), Float(0.6), Float(1.0)] {
            try {
                try camera.lockForConfiguration()
                defer { camera.unlockForConfiguration() }
                try camera.setTorchModeOn(level: level)
            }()
            // Wait for hardware torch ramp to settle before sampling actual torchLevel.
            try await Task.sleep(for: .milliseconds(300))
            let actual = camera.torchLevel
            log.append(String(format: "req=%.2f actual=%.2f", level, actual))
        }
        return log
    }

    public func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error {
            finish(with: .failure(error))
            return
        }
        guard let dngData = photo.fileDataRepresentation() else {
            finish(with: .failure(ProbeError.captureFailed("Empty DNG representation")))
            return
        }
        finish(with: .success(dngData))
    }

    private struct SessionStopBox: @unchecked Sendable {
        let session: AVCaptureSession
    }

    private func finish(with result: Result<Data, Error>) {
        lock.lock()
        let cont = continuation
        continuation = nil
        let activeSession = session.map { SessionStopBox(session: $0) }
        session = nil
        photoOutput = nil
        lock.unlock()

        if let activeSession {
            sessionQueue.async {
                if activeSession.session.isRunning {
                    activeSession.session.stopRunning()
                }
                cont?.resume(with: result)
            }
        } else {
            cont?.resume(with: result)
        }
    }
}
