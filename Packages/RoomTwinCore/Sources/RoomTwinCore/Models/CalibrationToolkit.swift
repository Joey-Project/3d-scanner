import Foundation
import simd

public enum CalibrationToolKind: String, Codable, CaseIterable, Sendable {
    case steelRuler
    case plasticRuler
    case setSquare45
    case setSquare3060
    case protractor
    case a4Paper
    case standardCard
    case printedAprilTag
    case customRuler
    case photometricReference

    public var displayName: String {
        switch self {
        case .steelRuler: return "Steel Ruler"
        case .plasticRuler: return "Plastic Ruler"
        case .setSquare45: return "45° Set Square"
        case .setSquare3060: return "30°/60° Set Square"
        case .protractor: return "Protractor"
        case .a4Paper: return "A4 Paper"
        case .standardCard: return "Standard Card"
        case .printedAprilTag: return "Printed AprilTag"
        case .customRuler: return "Custom Ruler"
        case .photometricReference: return "Photometric Ref"
        }
    }
}

/// Physical calibration target (ruler, set square, protractor, A4 paper, card, AprilTag, or photometric card).
/// Tracks thickness parallax offset and `parentScaleToolId` for Scale Provenance Graph deduplication.
public struct CalibrationTargetRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var kind: CalibrationToolKind
    public var nominalLengthMeters: Double
    public var measuredLengthMeters: Double
    public var secondaryLengthMeters: Double?
    public var knownAngleDegrees: Double?
    public var thicknessOffsetMeters: Double
    public var toleranceMeters: Double
    public var isTransparentOrGlossy: Bool
    public var parentScaleToolId: String?
    public var reflectancePrior: Double?
    public var notes: String?

    public init(
        id: String = UUID().uuidString,
        name: String,
        kind: CalibrationToolKind,
        nominalLengthMeters: Double,
        measuredLengthMeters: Double? = nil,
        secondaryLengthMeters: Double? = nil,
        knownAngleDegrees: Double? = nil,
        thicknessOffsetMeters: Double = 0.001,
        toleranceMeters: Double = 0.0005,
        isTransparentOrGlossy: Bool = false,
        parentScaleToolId: String? = nil,
        reflectancePrior: Double? = nil,
        notes: String? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.nominalLengthMeters = nominalLengthMeters
        self.measuredLengthMeters = measuredLengthMeters ?? nominalLengthMeters
        self.secondaryLengthMeters = secondaryLengthMeters
        self.knownAngleDegrees = knownAngleDegrees
        self.thicknessOffsetMeters = thicknessOffsetMeters
        self.toleranceMeters = toleranceMeters
        self.isTransparentOrGlossy = isTransparentOrGlossy
        self.parentScaleToolId = parentScaleToolId
        self.reflectancePrior = reflectancePrior
        self.notes = notes
    }

    public static func defaultEverydayPresets() -> [CalibrationTargetRecord] {
        [
            CalibrationTargetRecord(
                id: "preset-steel-ruler-300",
                name: "30cm Steel Ruler",
                kind: .steelRuler,
                nominalLengthMeters: 0.300,
                thicknessOffsetMeters: 0.0010,
                toleranceMeters: 0.0003
            ),
            CalibrationTargetRecord(
                id: "preset-plastic-ruler-150",
                name: "15cm Plastic Ruler",
                kind: .plasticRuler,
                nominalLengthMeters: 0.150,
                thicknessOffsetMeters: 0.0025,
                toleranceMeters: 0.0006,
                isTransparentOrGlossy: true
            ),
            CalibrationTargetRecord(
                id: "preset-setsquare-45",
                name: "45° Set Square (20cm)",
                kind: .setSquare45,
                nominalLengthMeters: 0.200,
                secondaryLengthMeters: 0.200,
                knownAngleDegrees: 45.0,
                thicknessOffsetMeters: 0.0020,
                toleranceMeters: 0.0006,
                isTransparentOrGlossy: true
            ),
            CalibrationTargetRecord(
                id: "preset-a4-paper",
                name: "A4 Paper (Long Edge 297mm)",
                kind: .a4Paper,
                nominalLengthMeters: 0.297,
                secondaryLengthMeters: 0.210,
                knownAngleDegrees: 90.0,
                thicknessOffsetMeters: 0.0001,
                toleranceMeters: 0.0010,
                reflectancePrior: 0.85
            ),
            CalibrationTargetRecord(
                id: "preset-iso-card",
                name: "ISO Card (85.6mm)",
                kind: .standardCard,
                nominalLengthMeters: 0.0856,
                secondaryLengthMeters: 0.05398,
                knownAngleDegrees: 90.0,
                thicknessOffsetMeters: 0.0008,
                toleranceMeters: 0.0003
            ),
            CalibrationTargetRecord(
                id: "preset-apriltag-100",
                name: "Printed AprilTag (100mm)",
                kind: .printedAprilTag,
                nominalLengthMeters: 0.100,
                secondaryLengthMeters: 0.100,
                knownAngleDegrees: 90.0,
                thicknessOffsetMeters: 0.0002,
                toleranceMeters: 0.0008
            ),
        ]
    }
}

public struct RulerScaleSolution: Sendable, Equatable {
    public var toolId: String
    public var toolName: String
    public var provenanceRootId: String
    public var provenanceRootHash: Int32
    public var rawMeasuredMeters: Double
    public var thicknessCompensatedMeters: Double
    public var trueLengthMeters: Double
    public var scaleFactor: Double
    public var relativeErrorPercent: Double
    public var relativeScaleStd: Double
}

public enum RulerCalibrationSolver {
    /// Resolves the root physical scale master in the Scale Provenance Graph (guarding cycles).
    public static func resolveProvenanceRootId(
        for tool: CalibrationTargetRecord,
        in allTools: [CalibrationTargetRecord]
    ) -> String {
        let byId = Dictionary(uniqueKeysWithValues: allTools.map { ($0.id, $0) })
        var current = tool
        var visited: Set<String> = [current.id]
        while let parentId = current.parentScaleToolId,
            !visited.contains(parentId),
            let parent = byId[parentId]
        {
            visited.insert(parentId)
            current = parent
        }
        return current.id
    }

    public static func stableHash32(_ text: String) -> Int32 {
        var h: UInt32 = 2_166_136_261
        for b in text.utf8 {
            h ^= UInt32(b)
            h = h &* 16_777_619
        }
        let signed = Int32(bitPattern: h)
        return signed == 0 ? 1 : signed
    }

    /// Computes a thickness-compensated scale calibration from two tapped 3D endpoints on a ruler/target.
    public static func solve(
        pointAWorld: SIMD3<Double>,
        pointBWorld: SIMD3<Double>,
        cameraWorldPos: SIMD3<Double>,
        tool: CalibrationTargetRecord,
        allTools: [CalibrationTargetRecord],
        endpointLocalizationStdMeters: Double = 0.0025
    ) -> RulerScaleSolution? {
        let rawDist = simd_distance(pointAWorld, pointBWorld)
        guard rawDist >= 0.02, tool.measuredLengthMeters >= 0.02 else { return nil }

        // Compensate parallax shift when the ruler sits `thicknessOffsetMeters` proud of the backing surface.
        let halfThick = max(0.0, tool.thicknessOffsetMeters) * 0.5
        let dirA = simd_normalize(pointAWorld - cameraWorldPos)
        let dirB = simd_normalize(pointBWorld - cameraWorldPos)
        let compA = pointAWorld + dirA * halfThick
        let compB = pointBWorld + dirB * halfThick
        let compDist = simd_distance(compA, compB)
        guard compDist >= 0.02 else { return nil }

        let trueLen = tool.measuredLengthMeters
        let scale = trueLen / compDist
        let relErrPct = (scale - 1.0) * 100.0

        // Combine tool manufacturing tolerance and 2-endpoint localization uncertainty.
        let relTool = tool.toleranceMeters / trueLen
        let relTap = (sqrt(2.0) * endpointLocalizationStdMeters) / compDist
        let relStd = max(0.0008, sqrt(relTool * relTool + relTap * relTap))

        let rootId = resolveProvenanceRootId(for: tool, in: allTools)
        return RulerScaleSolution(
            toolId: tool.id,
            toolName: tool.name,
            provenanceRootId: rootId,
            provenanceRootHash: stableHash32(rootId),
            rawMeasuredMeters: rawDist,
            thicknessCompensatedMeters: compDist,
            trueLengthMeters: trueLen,
            scaleFactor: scale,
            relativeErrorPercent: relErrPct,
            relativeScaleStd: relStd
        )
    }
}

private struct CalibrationToolkitDocument: Codable {
    var schemaVersion: UInt32 = 1
    var targets: [CalibrationTargetRecord]
}

/// CBOR-persisted Personal Measurement Toolkit store (rulers, set squares, protractors, A4, cards, tags).
public final class CalibrationToolkitStore: @unchecked Sendable {
    public let fileURL: URL
    private let encoder = RoomTwinCBOREncoder()
    private let decoder = RoomTwinCBORDecoder()
    private let lock = NSLock()

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func loadAll() throws -> [CalibrationTargetRecord] {
        lock.lock()
        defer { lock.unlock() }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return CalibrationTargetRecord.defaultEverydayPresets()
        }
        let data = try Data(contentsOf: fileURL)
        let doc = try decoder.decode(CalibrationToolkitDocument.self, from: data)
        return doc.targets.isEmpty ? CalibrationTargetRecord.defaultEverydayPresets() : doc.targets
    }

    @discardableResult
    public func upsert(_ target: CalibrationTargetRecord) throws -> [CalibrationTargetRecord] {
        lock.lock()
        defer { lock.unlock() }
        var list = (try? loadUnlocked()) ?? CalibrationTargetRecord.defaultEverydayPresets()
        if let idx = list.firstIndex(where: { $0.id == target.id }) {
            list[idx] = target
        } else {
            list.insert(target, at: 0)
        }
        try saveUnlocked(list)
        return list
    }

    private func loadUnlocked() throws -> [CalibrationTargetRecord] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return CalibrationTargetRecord.defaultEverydayPresets()
        }
        let data = try Data(contentsOf: fileURL)
        return try decoder.decode(CalibrationToolkitDocument.self, from: data).targets
    }

    private func saveUnlocked(_ targets: [CalibrationTargetRecord]) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try encoder.encode(CalibrationToolkitDocument(targets: targets))
        try data.write(to: fileURL, options: .atomic)
    }
}
