import Foundation
import simd

/// One placed furniture or structural instance inside a room (4-DoF gravity-locked pose).
public struct RoomObjectInstance: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var assetId: String
    public var name: String
    public var roomId: String
    public var rigidity: ObjectRigidity
    public var surfaceOpticalKind: SurfaceOpticalKind
    public var xMeters: Double
    public var yMeters: Double
    public var zMeters: Double
    public var yawRadians: Double
    public var widthMeters: Double
    public var heightMeters: Double
    public var depthMeters: Double
    public var widthStdMeters: Double
    public var heightStdMeters: Double
    public var depthStdMeters: Double
    public var depthObserved: Bool
    public var hasUnboundedUnknownFace: Bool
    /// Optional articulated front swing clearance (e.g. cabinet door / drawer opening arc in meters).
    public var swingClearanceMeters: Double
    public var swingOpenEnabled: Bool
    public var contactMode: PlacementContactMode
    public var wallContactFace: PlacementWallFace
    public var focusLOD: FocusLODLevel
    public var lastObservedEpochId: String

    public init(
        id: String = UUID().uuidString,
        assetId: String,
        name: String,
        roomId: String = "room-main",
        rigidity: ObjectRigidity = .static,
        surfaceOpticalKind: SurfaceOpticalKind = .standard,
        xMeters: Double = 0,
        yMeters: Double = 0,
        zMeters: Double = 0,
        yawRadians: Double = 0,
        widthMeters: Double,
        heightMeters: Double,
        depthMeters: Double,
        widthStdMeters: Double = 0.01,
        heightStdMeters: Double = 0.01,
        depthStdMeters: Double = 0.01,
        depthObserved: Bool = true,
        hasUnboundedUnknownFace: Bool = false,
        swingClearanceMeters: Double = 0,
        swingOpenEnabled: Bool = false,
        contactMode: PlacementContactMode = .floorGravity,
        wallContactFace: PlacementWallFace = .backNegZ,
        focusLOD: FocusLODLevel = .lod1RoomContext,
        lastObservedEpochId: String = "epoch-1"
    ) {
        self.id = id
        self.assetId = assetId
        self.name = name
        self.roomId = roomId
        self.rigidity = rigidity
        self.surfaceOpticalKind = surfaceOpticalKind
        self.xMeters = xMeters
        self.yMeters = yMeters
        self.zMeters = zMeters
        self.yawRadians = yawRadians
        self.widthMeters = widthMeters
        self.heightMeters = heightMeters
        self.depthMeters = depthMeters
        self.widthStdMeters = widthStdMeters
        self.heightStdMeters = heightStdMeters
        self.depthStdMeters = depthStdMeters
        self.depthObserved = depthObserved
        self.hasUnboundedUnknownFace = hasUnboundedUnknownFace
        self.swingClearanceMeters = swingClearanceMeters
        self.swingOpenEnabled = swingOpenEnabled
        self.contactMode = contactMode
        self.wallContactFace = wallContactFace
        self.focusLOD = focusLOD
        self.lastObservedEpochId = lastObservedEpochId
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        assetId = try c.decode(String.self, forKey: .assetId)
        name = try c.decode(String.self, forKey: .name)
        roomId = try c.decode(String.self, forKey: .roomId)
        rigidity = try c.decode(ObjectRigidity.self, forKey: .rigidity)
        surfaceOpticalKind = try c.decodeIfPresent(SurfaceOpticalKind.self, forKey: .surfaceOpticalKind) ?? .standard
        xMeters = try c.decode(Double.self, forKey: .xMeters)
        yMeters = try c.decode(Double.self, forKey: .yMeters)
        zMeters = try c.decode(Double.self, forKey: .zMeters)
        yawRadians = try c.decode(Double.self, forKey: .yawRadians)
        widthMeters = try c.decode(Double.self, forKey: .widthMeters)
        heightMeters = try c.decode(Double.self, forKey: .heightMeters)
        depthMeters = try c.decode(Double.self, forKey: .depthMeters)
        widthStdMeters = try c.decode(Double.self, forKey: .widthStdMeters)
        heightStdMeters = try c.decode(Double.self, forKey: .heightStdMeters)
        depthStdMeters = try c.decode(Double.self, forKey: .depthStdMeters)
        depthObserved = try c.decodeIfPresent(Bool.self, forKey: .depthObserved) ?? true
        hasUnboundedUnknownFace = try c.decode(Bool.self, forKey: .hasUnboundedUnknownFace)
        swingClearanceMeters = try c.decode(Double.self, forKey: .swingClearanceMeters)
        swingOpenEnabled = try c.decode(Bool.self, forKey: .swingOpenEnabled)
        contactMode = try c.decodeIfPresent(PlacementContactMode.self, forKey: .contactMode) ?? .floorGravity
        wallContactFace = try c.decodeIfPresent(PlacementWallFace.self, forKey: .wallContactFace) ?? .backNegZ
        focusLOD = try c.decode(FocusLODLevel.self, forKey: .focusLOD)
        lastObservedEpochId = try c.decode(String.self, forKey: .lastObservedEpochId)
    }

    public static func from(asset: PersonalObjectAsset, roomId: String = "room-main", x: Double = 0, z: Double = 0) -> RoomObjectInstance {
        RoomObjectInstance(
            assetId: asset.id,
            name: asset.name,
            roomId: roomId,
            rigidity: asset.rigidity,
            surfaceOpticalKind: asset.surfaceOpticalKind,
            xMeters: x,
            yMeters: 0,
            zMeters: z,
            yawRadians: 0,
            widthMeters: asset.primitive.widthMeters,
            heightMeters: asset.primitive.heightMeters,
            depthMeters: asset.primitive.depthMeters,
            widthStdMeters: asset.primitive.widthStdMeters,
            heightStdMeters: asset.primitive.heightStdMeters,
            depthStdMeters: asset.primitive.depthStdMeters,
            depthObserved: asset.fittedShape?.depthObserved ?? true,
            hasUnboundedUnknownFace: asset.primitive.hasUnboundedUnknownFace,
            swingClearanceMeters: asset.rigidity == .articulated ? max(0.35, asset.articulatedSwingMeters) : asset.articulatedSwingMeters,
            swingOpenEnabled: asset.rigidity == .articulated
        )
    }
}

public enum RoomFootprintStyle: String, Codable, CaseIterable, Sendable {
    case orthogonalPolygon
    case rawPolygon

    public var displayName: String {
        switch self {
        case .orthogonalPolygon: return "直角规整"
        case .rawPolygon: return "原始折线(弧墙)"
        }
    }
}

public enum RoomOpeningKind: String, Codable, CaseIterable, Sendable {
    case doorway
    case window

    public var displayName: String {
        switch self {
        case .doorway: return "门洞"
        case .window: return "窗户"
        }
    }
}

public struct RoomPoint2D: Codable, Sendable, Equatable {
    public var x: Double
    public var z: Double

    public init(x: Double, z: Double) {
        self.x = x
        self.z = z
    }

    public var simd: SIMD2<Double> { SIMD2<Double>(x, z) }
}

/// Persisted doorway or window opening along a room wall (rendered in 3D AR, 2D floorplan, and OBJ export).
public struct RoomOpeningRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var kind: RoomOpeningKind
    public var label: String
    public var startX: Double
    public var startZ: Double
    public var endX: Double
    public var endZ: Double
    public var floorOffsetMeters: Double
    public var heightMeters: Double

    public init(
        id: String = UUID().uuidString,
        kind: RoomOpeningKind,
        label: String? = nil,
        startX: Double,
        startZ: Double,
        endX: Double,
        endZ: Double,
        floorOffsetMeters: Double = 0.0,
        heightMeters: Double = 2.05
    ) {
        self.id = id
        self.kind = kind
        self.label = label ?? kind.displayName
        self.startX = startX
        self.startZ = startZ
        self.endX = endX
        self.endZ = endZ
        self.floorOffsetMeters = floorOffsetMeters
        self.heightMeters = heightMeters
    }

    public var widthMeters: Double {
        hypot(endX - startX, endZ - startZ)
    }

    public var centerXZ: SIMD2<Double> {
        SIMD2<Double>((startX + endX) * 0.5, (startZ + endZ) * 0.5)
    }
}

public struct RoomShellRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var widthMeters: Double
    public var depthMeters: Double
    public var heightMeters: Double
    public var wallStdMeters: Double
    /// Ordered 2D polygon vertices in room XZ coordinates (supports L-shaped, U-shaped / 凹字形 corridors & curved rooms).
    public var footprintPolygon: [RoomPoint2D]
    public var footprintStyle: RoomFootprintStyle
    public var openings: [RoomOpeningRecord]

    public init(
        id: String = "room-main",
        name: String = "主房间",
        widthMeters: Double = 3.8,
        depthMeters: Double = 4.6,
        heightMeters: Double = 2.6,
        wallStdMeters: Double = 0.008,
        footprintPolygon: [RoomPoint2D] = [],
        footprintStyle: RoomFootprintStyle = .orthogonalPolygon,
        openings: [RoomOpeningRecord] = []
    ) {
        self.id = id
        self.name = name
        self.widthMeters = widthMeters
        self.depthMeters = depthMeters
        self.heightMeters = heightMeters
        self.wallStdMeters = wallStdMeters
        self.footprintPolygon = footprintPolygon
        self.footprintStyle = footprintStyle
        self.openings = openings
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        widthMeters = try c.decode(Double.self, forKey: .widthMeters)
        depthMeters = try c.decode(Double.self, forKey: .depthMeters)
        heightMeters = try c.decode(Double.self, forKey: .heightMeters)
        wallStdMeters = try c.decode(Double.self, forKey: .wallStdMeters)
        footprintPolygon = try c.decodeIfPresent([RoomPoint2D].self, forKey: .footprintPolygon) ?? []
        footprintStyle = try c.decodeIfPresent(RoomFootprintStyle.self, forKey: .footprintStyle) ?? .orthogonalPolygon
        openings = try c.decodeIfPresent([RoomOpeningRecord].self, forKey: .openings) ?? []
    }

    /// Returns the actual scanned room polygon when present, or the fallback rectangular perimeter.
    public func effectivePolygonXZ() -> [SIMD2<Double>] {
        if footprintPolygon.count >= 3 {
            return footprintPolygon.map(\.simd)
        }
        let hw = widthMeters * 0.5
        let hd = depthMeters * 0.5
        return [
            SIMD2(-hw, -hd),
            SIMD2(hw, -hd),
            SIMD2(hw, hd),
            SIMD2(-hw, hd),
        ]
    }
}

/// Virtual design layout strictly isolated from the physical `measuredInstances`.
public struct DesignLayoutScenario: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var instances: [RoomObjectInstance]

    public init(id: String = UUID().uuidString, name: String, instances: [RoomObjectInstance] = []) {
        self.id = id
        self.name = name
        self.instances = instances
    }
}

public struct RoomPlanDocument: Codable, Sendable, Equatable {
    public var schemaVersion: UInt32
    public var rooms: [RoomShellRecord]
    public var activeRoomId: String
    public var measuredInstances: [RoomObjectInstance]
    public var designLayouts: [DesignLayoutScenario]
    public var activeLayoutId: String

    public init(
        schemaVersion: UInt32 = 1,
        rooms: [RoomShellRecord] = [RoomShellRecord()],
        activeRoomId: String = "room-main",
        measuredInstances: [RoomObjectInstance] = [],
        designLayouts: [DesignLayoutScenario] = [DesignLayoutScenario(id: "layout-default", name: "虚拟排布方案 A")],
        activeLayoutId: String = "layout-default"
    ) {
        self.schemaVersion = schemaVersion
        self.rooms = rooms
        self.activeRoomId = activeRoomId
        self.measuredInstances = measuredInstances
        self.designLayouts = designLayouts
        self.activeLayoutId = activeLayoutId
    }
}

/// Assigns full-pipeline Focus-ROI LOD 0/1/2 levels across all room instances so iPhone 16 Pro
/// allocates full precision only to the active target while keeping same-room context light and other rooms culled.
public enum RoomLODManager {
    public static func assignLODs(
        instances: [RoomObjectInstance],
        activeFocusInstanceId: String?,
        activeRoomId: String
    ) -> [RoomObjectInstance] {
        instances.map { item in
            var copy = item
            if let focusId = activeFocusInstanceId, item.id == focusId {
                copy.focusLOD = .lod0ActiveFocus
            } else if item.roomId == activeRoomId {
                copy.focusLOD = .lod1RoomContext
            } else {
                copy.focusLOD = .lod2Background
            }
            return copy
        }
    }

    /// Returns only rigid static instances eligible as visual/geometric relocalization anchors.
    /// Articulated (doors/drawers), soft (curtains/textiles), and optically deceptive (mirrors/glass windows) objects are strictly excluded!
    public static func rigidLocalizationAnchors(from instances: [RoomObjectInstance], inRoomId roomId: String) -> [RoomObjectInstance] {
        instances.filter { $0.roomId == roomId && $0.rigidity == .static && !$0.surfaceOpticalKind.excludesFromRigidLocalization }
    }
}

// MARK: - Change Detection & Non-Rigid Isolation

public enum ChangeResolutionChoice: String, Codable, CaseIterable, Sendable {
    case markArticulated
    case markSoft
    case acceptObjectMoved
    case addAsSeparateObject
    case rejectAsScanOutlier

    public var displayName: String {
        switch self {
        case .markArticulated: return "可变物体（门/抽屉）"
        case .markSoft: return "软性材料（窗帘/织物）"
        case .acceptObjectMoved: return "物体确实移位了"
        case .addAsSeparateObject: return "作为新物体添加"
        case .rejectAsScanOutlier: return "忽略本次异常"
        }
    }
}

public struct ChangeDetectionEvent: Sendable, Equatable, Identifiable {
    public var id: String { instanceId }
    public var instanceId: String
    public var instanceName: String
    public var translationResidualMeters: Double
    public var yawResidualDegrees: Double
    public var suggestedChoice: ChangeResolutionChoice
}

public enum ChangeDetectionEngine {
    /// Detects significant cross-epoch displacement or deformation on an existing scene instance
    /// without letting moved doors/curtains pull static walls out of alignment.
    public static func detectChange(
        previous: RoomObjectInstance,
        newPositionWorld: SIMD3<Double>,
        newYawRadians: Double,
        translationThresholdMeters: Double = 0.06,
        yawThresholdDegrees: Double = 8.0
    ) -> ChangeDetectionEvent? {
        let prevPos = SIMD3<Double>(previous.xMeters, previous.yMeters, previous.zMeters)
        let transDiff = simd_distance(prevPos, newPositionWorld)
        var rawYawDiff = abs(newYawRadians - previous.yawRadians).truncatingRemainder(dividingBy: 2.0 * Double.pi)
        if rawYawDiff > Double.pi { rawYawDiff = 2.0 * Double.pi - rawYawDiff }
        let yawDiffDeg = rawYawDiff * 180.0 / Double.pi

        guard transDiff >= translationThresholdMeters || yawDiffDeg >= yawThresholdDegrees else {
            return nil
        }

        let suggestion: ChangeResolutionChoice
        if yawDiffDeg >= 12.0 && transDiff < 0.35 {
            suggestion = .markArticulated  // Hinged door / cabinet door swing signature
        } else if previous.rigidity == .soft {
            suggestion = .markSoft
        } else {
            suggestion = .acceptObjectMoved
        }

        return ChangeDetectionEvent(
            instanceId: previous.id,
            instanceName: previous.name,
            translationResidualMeters: transDiff,
            yawResidualDegrees: yawDiffDeg,
            suggestedChoice: suggestion
        )
    }

    public static func applyResolution(
        _ choice: ChangeResolutionChoice,
        to instance: RoomObjectInstance,
        observedPosition: SIMD3<Double>,
        observedYawRadians: Double,
        epochId: String
    ) -> RoomObjectInstance {
        var updated = instance
        switch choice {
        case .markArticulated:
            updated.rigidity = .articulated
            updated.swingClearanceMeters = max(0.35, updated.swingClearanceMeters)
            updated.swingOpenEnabled = true
            updated.lastObservedEpochId = epochId
        case .markSoft:
            updated.rigidity = .soft
            updated.widthStdMeters = max(updated.widthStdMeters, 0.03)
            updated.depthStdMeters = max(updated.depthStdMeters, 0.03)
            updated.lastObservedEpochId = epochId
        case .acceptObjectMoved:
            updated.xMeters = observedPosition.x
            updated.yMeters = observedPosition.y
            updated.zMeters = observedPosition.z
            updated.yawRadians = observedYawRadians
            updated.lastObservedEpochId = epochId
        case .addAsSeparateObject, .rejectAsScanOutlier:
            break
        }
        return updated
    }
}

/// CBOR-persisted Room Scene Graph store.
public final class RoomSceneStore: @unchecked Sendable {
    public let fileURL: URL
    private let encoder = RoomTwinCBOREncoder()
    private let decoder = RoomTwinCBORDecoder()
    private let lock = NSLock()

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func load() throws -> RoomPlanDocument {
        lock.lock()
        defer { lock.unlock() }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return RoomPlanDocument()
        }
        let data = try Data(contentsOf: fileURL)
        return try decoder.decode(RoomPlanDocument.self, from: data)
    }

    public func save(_ doc: RoomPlanDocument) throws {
        lock.lock()
        defer { lock.unlock() }
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try encoder.encode(doc)
        try data.write(to: fileURL, options: .atomic)
    }
}
