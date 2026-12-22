import Foundation

/// Lightweight S1 personal asset record: lets any scanned single object (or known everyday item)
/// be saved into the user's personal library for reuse, scale checking, and virtual slot fitting.
public struct PersonalObjectAsset: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var category: String
    public var rigidity: ObjectRigidity
    public var surfaceOpticalKind: SurfaceOpticalKind
    public var isReferenceItem: Bool
    public var primitive: PrimitiveBoxState
    public var fittedShape: FittedShapeState?
    public var articulatedSwingMeters: Double
    public var sourceBundleId: String?
    public var notes: String?
    public var createdUTC: String
    public var updatedUTC: String

    public init(
        id: String = UUID().uuidString,
        name: String,
        category: String = "furniture",
        rigidity: ObjectRigidity = .static,
        surfaceOpticalKind: SurfaceOpticalKind = .standard,
        isReferenceItem: Bool = false,
        primitive: PrimitiveBoxState,
        fittedShape: FittedShapeState? = nil,
        articulatedSwingMeters: Double = 0.0,
        sourceBundleId: String? = nil,
        notes: String? = nil,
        createdUTC: String = ISO8601DateFormatter().string(from: Date()),
        updatedUTC: String = ISO8601DateFormatter().string(from: Date())
    ) {
        self.id = id
        self.name = name
        self.category = category
        self.rigidity = rigidity
        self.surfaceOpticalKind = surfaceOpticalKind
        self.isReferenceItem = isReferenceItem
        self.primitive = primitive
        self.fittedShape = fittedShape
        self.articulatedSwingMeters = articulatedSwingMeters
        self.sourceBundleId = sourceBundleId
        self.notes = notes
        self.createdUTC = createdUTC
        self.updatedUTC = updatedUTC
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        category = try c.decode(String.self, forKey: .category)
        rigidity = try c.decode(ObjectRigidity.self, forKey: .rigidity)
        surfaceOpticalKind = try c.decodeIfPresent(SurfaceOpticalKind.self, forKey: .surfaceOpticalKind) ?? .standard
        isReferenceItem = try c.decode(Bool.self, forKey: .isReferenceItem)
        primitive = try c.decode(PrimitiveBoxState.self, forKey: .primitive)
        fittedShape = try c.decodeIfPresent(FittedShapeState.self, forKey: .fittedShape)
        articulatedSwingMeters = try c.decode(Double.self, forKey: .articulatedSwingMeters)
        sourceBundleId = try c.decodeIfPresent(String.self, forKey: .sourceBundleId)
        notes = try c.decodeIfPresent(String.self, forKey: .notes)
        createdUTC = try c.decode(String.self, forKey: .createdUTC)
        updatedUTC = try c.decode(String.self, forKey: .updatedUTC)
    }
}

private struct PersonalAssetLibraryDocument: Codable {
    var schemaVersion: UInt32 = 1
    var assets: [PersonalObjectAsset]
}

/// CBOR-persisted local store for single-object personal assets and everyday reference items.
public final class PersonalAssetStore: @unchecked Sendable {
    public let fileURL: URL
    private let encoder = RoomTwinCBOREncoder()
    private let decoder = RoomTwinCBORDecoder()
    private let lock = NSLock()

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func loadAll() throws -> [PersonalObjectAsset] {
        lock.lock()
        defer { lock.unlock() }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return []
        }
        let data = try Data(contentsOf: fileURL)
        let doc = try decoder.decode(PersonalAssetLibraryDocument.self, from: data)
        return doc.assets
    }

    @discardableResult
    public func upsert(_ asset: PersonalObjectAsset) throws -> [PersonalObjectAsset] {
        lock.lock()
        defer { lock.unlock() }
        var items = try loadUnlocked()
        if let idx = items.firstIndex(where: { $0.id == asset.id }) {
            items[idx] = asset
        } else {
            items.insert(asset, at: 0)
        }
        try saveUnlocked(items)
        return items
    }

    @discardableResult
    public func delete(id: String) throws -> [PersonalObjectAsset] {
        lock.lock()
        defer { lock.unlock() }
        var items = try loadUnlocked()
        items.removeAll { $0.id == id }
        try saveUnlocked(items)
        return items
    }

    private func loadUnlocked() throws -> [PersonalObjectAsset] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        let data = try Data(contentsOf: fileURL)
        return try decoder.decode(PersonalAssetLibraryDocument.self, from: data).assets
    }

    private func saveUnlocked(_ items: [PersonalObjectAsset]) throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let doc = PersonalAssetLibraryDocument(assets: items)
        let data = try encoder.encode(doc)
        try data.write(to: fileURL, options: .atomic)
    }
}
