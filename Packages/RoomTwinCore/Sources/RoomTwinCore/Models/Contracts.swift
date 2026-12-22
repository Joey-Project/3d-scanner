import Foundation
import simd

public enum RoomTwinSchema {
    public static let manifestVersion: UInt32 = 1
    public static let binaryBlockVersion: UInt16 = 1
    public static let defaultChunkSizeBytes: Int = 64 * 1024 * 1024  // 64 MiB chunks (FAT32/exFAT safe)
}

public enum FocusLODLevel: Int, Codable, Sendable {
    case lod0ActiveFocus = 0
    case lod1RoomContext = 1
    case lod2Background = 2
}

public enum ObjectRigidity: String, Codable, Sendable {
    case `static`
    case articulated
    case soft
}

/// Optical/reflective surface classification that actively protects geometry fitting & relocalization:
/// - `mirror` & `glassWindow`: reject phantom behind-mirror / see-through outdoor depth, prefer planar frame fitting,
///   and strictly exclude from visual/geometric relocalization anchor pools.
/// - `glossyMetal`: warns of specular highlights and prepares metadata for S3+ active optics.
public enum SurfaceOpticalKind: String, Codable, CaseIterable, Sendable {
    case standard
    case mirror
    case glassWindow
    case glossyMetal

    public var displayName: String {
        switch self {
        case .standard: return "普通"
        case .mirror: return "镜面"
        case .glassWindow: return "玻璃/窗"
        case .glossyMetal: return "亮面金属"
        }
    }

    public var rejectsInteriorDepth: Bool {
        self == .mirror || self == .glassWindow
    }

    public var excludesFromRigidLocalization: Bool {
        self == .mirror || self == .glassWindow
    }
}

/// Filters raw LiDAR / depth points on mirrors and glass windows to reject phantom behind-mirror reflections
/// or through-window outdoor returns, retaining front-plane and frame/border geometry.
public enum OpticalSurfacePointFilter {
    /// Builds the front-pane acceptance predicate used by both point fitting and real-mesh extraction so
    /// mirror/window exports reject the exact same behind-pane phantom geometry as the fitted shape.
    public static func makeFrontPlanePredicate(
        from points: [SIMD3<Double>],
        seedWorldPos: SIMD3<Double>,
        seedNormalWorld: SIMD3<Double>,
        opticalKind: SurfaceOpticalKind,
        cameraWorldPos: SIMD3<Double>
    ) -> ((SIMD3<Double>) -> Bool)? {
        guard opticalKind.rejectsInteriorDepth, points.count >= 8 else {
            return nil
        }
        var n = simd_length(seedNormalWorld) > 1e-4 ? simd_normalize(seedNormalWorld) : SIMD3<Double>(0, 0, 1)
        // Orient normal toward the camera so positive signed distance = toward user, negative = behind mirror/window!
        if simd_dot(n, cameraWorldPos - seedWorldPos) < 0 {
            n = -n
        }

        // Anchor reference plane to the seeded front surface (`d == 0.0`) whenever the seed has supporting
        // frame/pane points within ±6.5cm, so even 90%+ behind-mirror/outdoor returns NEVER hijack the plane!
        let signedDists = points.map { simd_dot($0 - seedWorldPos, n) }
        let seedCluster = signedDists.filter { $0 >= -0.065 && $0 <= 0.065 }.sorted()
        let frontRef: Double
        if !seedCluster.isEmpty {
            frontRef = seedCluster[seedCluster.count / 2]
        } else {
            // Fallback only if zero points exist near the seeded pane: use the front-most cluster (92nd pct)
            let sorted = signedDists.sorted()
            let frontIdx = min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * 0.92)))
            frontRef = sorted[frontIdx]
        }

        // Keep ONLY geometry within [-0.055m, +0.065m] of the front frame plane.
        return { pt in
            let rel = simd_dot(pt - seedWorldPos, n) - frontRef
            return rel >= -0.055 && rel <= 0.065
        }
    }

    public static func filterPoints(
        _ points: [SIMD3<Double>],
        seedWorldPos: SIMD3<Double>,
        seedNormalWorld: SIMD3<Double>,
        opticalKind: SurfaceOpticalKind,
        cameraWorldPos: SIMD3<Double>
    ) -> [SIMD3<Double>] {
        guard
            let predicate = makeFrontPlanePredicate(
                from: points,
                seedWorldPos: seedWorldPos,
                seedNormalWorld: seedNormalWorld,
                opticalKind: opticalKind,
                cameraWorldPos: cameraWorldPos
            )
        else {
            return points
        }
        // NEVER fall back to returning rejected behind-mirror / through-window phantom points when support is insufficient!
        return points.filter(predicate)
    }
}

public enum ObservabilitySource: String, Codable, Sendable {
    case observed
    case constrained
    case inferred
    case userMeasured
    case userAssumed
    case unknown
}

public enum AnchorEpochStatus: String, Codable, Sendable {
    case stationary
    case moved
    case unverified
}

public enum RetentionClass: String, Codable, Sendable {
    case e0CoreEvidence
    case e1Supporting
    case e2Debug
}

public enum CaptureTrack: String, Codable, Sendable {
    case arkitGuided
    case avFoundationPrecision
    case activeOpticalProbe
}

public enum FitDecisionStatus: String, Codable, Sendable {
    case pass
    case fail
    case marginalNeedsRemeasure
    case blockedByUnknown
}

public struct GravityCalibrationRecord: Codable, Sendable, Equatable {
    public var correctionModeEnabled: Bool
    public var pitchOffsetRadians: Double
    public var rollOffsetRadians: Double
    public var referenceNote: String?

    public init(
        correctionModeEnabled: Bool = false,
        pitchOffsetRadians: Double = 0,
        rollOffsetRadians: Double = 0,
        referenceNote: String? = nil
    ) {
        self.correctionModeEnabled = correctionModeEnabled
        self.pitchOffsetRadians = pitchOffsetRadians
        self.rollOffsetRadians = rollOffsetRadians
        self.referenceNote = referenceNote
    }
}

public struct CameraFormatSummary: Codable, Sendable, Equatable {
    public var deviceType: String
    public var position: String
    public var maxPhotoWidth: Int
    public var maxPhotoHeight: Int
    public var maxVideoWidth: Int
    public var maxVideoHeight: Int
    public var maxFrameRate: Double
    public var supportsDepth: Bool
    public var supportsBayerRAW: Bool
    public var supportsAppleProRAW: Bool
    public var minFocusDistanceMillimeters: Double?

    public init(
        deviceType: String,
        position: String,
        maxPhotoWidth: Int,
        maxPhotoHeight: Int,
        maxVideoWidth: Int,
        maxVideoHeight: Int,
        maxFrameRate: Double,
        supportsDepth: Bool,
        supportsBayerRAW: Bool,
        supportsAppleProRAW: Bool,
        minFocusDistanceMillimeters: Double? = nil
    ) {
        self.deviceType = deviceType
        self.position = position
        self.maxPhotoWidth = maxPhotoWidth
        self.maxPhotoHeight = maxPhotoHeight
        self.maxVideoWidth = maxVideoWidth
        self.maxVideoHeight = maxVideoHeight
        self.maxFrameRate = maxFrameRate
        self.supportsDepth = supportsDepth
        self.supportsBayerRAW = supportsBayerRAW
        self.supportsAppleProRAW = supportsAppleProRAW
        self.minFocusDistanceMillimeters = minFocusDistanceMillimeters
    }
}

public struct DeviceCapabilityProfile: Codable, Sendable, Equatable {
    public var modelIdentifier: String
    public var osVersion: String
    public var gpuName: String
    public var supportsRayTracing: Bool
    public var supportsARKitSceneDepth: Bool
    public var supportsHighResARKitFrame: Bool
    public var supportsMultiCam: Bool
    public var multiCamSetCount: Int
    public var displayMaxFPS: Int
    public var cameras: [CameraFormatSummary]
    public var probedUTC: String

    public init(
        modelIdentifier: String,
        osVersion: String,
        gpuName: String,
        supportsRayTracing: Bool,
        supportsARKitSceneDepth: Bool,
        supportsHighResARKitFrame: Bool,
        supportsMultiCam: Bool,
        multiCamSetCount: Int,
        displayMaxFPS: Int,
        cameras: [CameraFormatSummary],
        probedUTC: String
    ) {
        self.modelIdentifier = modelIdentifier
        self.osVersion = osVersion
        self.gpuName = gpuName
        self.supportsRayTracing = supportsRayTracing
        self.supportsARKitSceneDepth = supportsARKitSceneDepth
        self.supportsHighResARKitFrame = supportsHighResARKitFrame
        self.supportsMultiCam = supportsMultiCam
        self.multiCamSetCount = multiCamSetCount
        self.displayMaxFPS = displayMaxFPS
        self.cameras = cameras
        self.probedUTC = probedUTC
    }
}

public struct CameraIntrinsicsRecord: Codable, Sendable, Equatable {
    public var fx: Double
    public var fy: Double
    public var cx: Double
    public var cy: Double
    public var width: Int
    public var height: Int

    public init(fx: Double, fy: Double, cx: Double, cy: Double, width: Int, height: Int) {
        self.fx = fx
        self.fy = fy
        self.cx = cx
        self.cy = cy
        self.width = width
        self.height = height
    }
}

public struct PoseRecord: Codable, Sendable, Equatable {
    public var tx: Double
    public var ty: Double
    public var tz: Double
    public var qx: Double
    public var qy: Double
    public var qz: Double
    public var qw: Double

    public init(tx: Double, ty: Double, tz: Double, qx: Double, qy: Double, qz: Double, qw: Double) {
        self.tx = tx
        self.ty = ty
        self.tz = tz
        self.qx = qx
        self.qy = qy
        self.qz = qz
        self.qw = qw
    }
}

public struct IMUSampleRecord: Sendable, Equatable {
    public var timestampSeconds: Double
    public var accelX: Float
    public var accelY: Float
    public var accelZ: Float
    public var gyroX: Float
    public var gyroY: Float
    public var gyroZ: Float
    public var gravityX: Float
    public var gravityY: Float
    public var gravityZ: Float

    public init(
        timestampSeconds: Double,
        accelX: Float, accelY: Float, accelZ: Float,
        gyroX: Float, gyroY: Float, gyroZ: Float,
        gravityX: Float, gravityY: Float, gravityZ: Float
    ) {
        self.timestampSeconds = timestampSeconds
        self.accelX = accelX
        self.accelY = accelY
        self.accelZ = accelZ
        self.gyroX = gyroX
        self.gyroY = gyroY
        self.gyroZ = gyroZ
        self.gravityX = gravityX
        self.gravityY = gravityY
        self.gravityZ = gravityZ
    }
}

public struct BlobChunkRef: Codable, Sendable, Equatable {
    public var relativePath: String
    public var byteCount: Int
    public var sha256Hex: String

    public init(relativePath: String, byteCount: Int, sha256Hex: String) {
        self.relativePath = relativePath
        self.byteCount = byteCount
        self.sha256Hex = sha256Hex
    }
}

public struct BlobRefRecord: Codable, Sendable, Equatable {
    public var id: String
    public var kind: String
    public var encoding: String
    public var totalByteCount: Int
    public var sha256Hex: String
    public var chunks: [BlobChunkRef]

    public init(
        id: String,
        kind: String,
        encoding: String,
        totalByteCount: Int,
        sha256Hex: String,
        chunks: [BlobChunkRef]
    ) {
        self.id = id
        self.kind = kind
        self.encoding = encoding
        self.totalByteCount = totalByteCount
        self.sha256Hex = sha256Hex
        self.chunks = chunks
    }
}

public struct ObservationRecord: Codable, Sendable, Equatable {
    public var id: String
    public var sessionId: String
    public var epochId: String
    public var track: CaptureTrack
    public var sensorId: String
    public var monotonicTimestampSeconds: Double
    public var exposureDurationSeconds: Double?
    public var iso: Double?
    public var intrinsics: CameraIntrinsicsRecord?
    public var initialPoseWorldFromCamera: PoseRecord?
    public var focusLOD: FocusLODLevel
    public var retentionClass: RetentionClass
    public var sharpnessScore: Double?
    public var imageBlobId: String?
    public var rawBlobId: String?
    public var depthBlobId: String?
    public var confidenceBlobId: String?
    public var imuBlobId: String?
    public var selectedPointsBlobId: String?
    public var notes: String?

    public init(
        id: String,
        sessionId: String,
        epochId: String,
        track: CaptureTrack,
        sensorId: String,
        monotonicTimestampSeconds: Double,
        exposureDurationSeconds: Double? = nil,
        iso: Double? = nil,
        intrinsics: CameraIntrinsicsRecord? = nil,
        initialPoseWorldFromCamera: PoseRecord? = nil,
        focusLOD: FocusLODLevel = .lod0ActiveFocus,
        retentionClass: RetentionClass = .e0CoreEvidence,
        sharpnessScore: Double? = nil,
        imageBlobId: String? = nil,
        rawBlobId: String? = nil,
        depthBlobId: String? = nil,
        confidenceBlobId: String? = nil,
        imuBlobId: String? = nil,
        selectedPointsBlobId: String? = nil,
        notes: String? = nil
    ) {
        self.id = id
        self.sessionId = sessionId
        self.epochId = epochId
        self.track = track
        self.sensorId = sensorId
        self.monotonicTimestampSeconds = monotonicTimestampSeconds
        self.exposureDurationSeconds = exposureDurationSeconds
        self.iso = iso
        self.intrinsics = intrinsics
        self.initialPoseWorldFromCamera = initialPoseWorldFromCamera
        self.focusLOD = focusLOD
        self.retentionClass = retentionClass
        self.sharpnessScore = sharpnessScore
        self.imageBlobId = imageBlobId
        self.rawBlobId = rawBlobId
        self.depthBlobId = depthBlobId
        self.confidenceBlobId = confidenceBlobId
        self.imuBlobId = imuBlobId
        self.selectedPointsBlobId = selectedPointsBlobId
        self.notes = notes
    }
}

public struct AnchorEpochRecord: Codable, Sendable, Equatable {
    public var epochId: String
    public var targetId: String
    public var sessionId: String
    public var status: AnchorEpochStatus
    public var worldPose: PoseRecord?

    public init(
        epochId: String,
        targetId: String,
        sessionId: String,
        status: AnchorEpochStatus,
        worldPose: PoseRecord? = nil
    ) {
        self.epochId = epochId
        self.targetId = targetId
        self.sessionId = sessionId
        self.status = status
        self.worldPose = worldPose
    }
}

public struct BundleManifest: Codable, Sendable, Equatable {
    public var schemaVersion: UInt32
    public var bundleId: String
    public var createdUTC: String
    public var updatedUTC: String
    public var deviceProfile: DeviceCapabilityProfile?
    public var gravityCalibration: GravityCalibrationRecord
    public var anchorEpochs: [AnchorEpochRecord]
    public var observations: [ObservationRecord]
    public var blobs: [BlobRefRecord]
    public var committed: Bool

    public init(
        schemaVersion: UInt32 = RoomTwinSchema.manifestVersion,
        bundleId: String,
        createdUTC: String,
        updatedUTC: String,
        deviceProfile: DeviceCapabilityProfile? = nil,
        gravityCalibration: GravityCalibrationRecord = GravityCalibrationRecord(),
        anchorEpochs: [AnchorEpochRecord] = [],
        observations: [ObservationRecord] = [],
        blobs: [BlobRefRecord] = [],
        committed: Bool = false
    ) {
        self.schemaVersion = schemaVersion
        self.bundleId = bundleId
        self.createdUTC = createdUTC
        self.updatedUTC = updatedUTC
        self.deviceProfile = deviceProfile
        self.gravityCalibration = gravityCalibration
        self.anchorEpochs = anchorEpochs
        self.observations = observations
        self.blobs = blobs
        self.committed = committed
    }
}
