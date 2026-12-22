import CryptoKit
import Foundation

public enum ObservationBundleError: Error, LocalizedError, Sendable {
    case manifestMissing(URL)
    case missingChunk(String)
    case chunkHashMismatch(path: String, expected: String, actual: String)
    case blobHashMismatch(id: String, expected: String, actual: String)
    case blobNotFound(String)
    case insufficientDiskSpace(requiredBytes: Int64, availableBytes: Int64)

    public var errorDescription: String? {
        switch self {
        case .manifestMissing(let url): return "Bundle manifest missing at \(url.path)"
        case .missingChunk(let path): return "Missing chunk file: \(path)"
        case .chunkHashMismatch(let p, let e, let a): return "Chunk SHA-256 mismatch for \(p): expected \(e), actual \(a)"
        case .blobHashMismatch(let id, let e, let a): return "Blob SHA-256 mismatch for \(id): expected \(e), actual \(a)"
        case .blobNotFound(let id): return "Blob not found in manifest: \(id)"
        case .insufficientDiskSpace(let req, let avail): return "Insufficient disk space: need \(req)B, available \(avail)B"
        }
    }
}

public struct BundleVerificationReport: Sendable, Equatable {
    public var bundleId: String
    public var schemaVersion: UInt32
    public var observationCount: Int
    public var blobCount: Int
    public var chunkCount: Int
    public var totalVerifiedBytes: Int
    public var committed: Bool
}

public struct ArchiveSyncReport: Sendable, Equatable {
    public var destinationURL: URL
    public var chunksCopied: Int
    public var chunksSkippedAlreadyVerified: Int
    public var bytesCopied: Int
    public var verifiedAfterSync: Bool
}

public enum SHA256Hex {
    public static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

public final class ObservationBundleWriter: @unchecked Sendable {
    public static let manifestFileName = "manifest.cbor"

    public let rootURL: URL
    public let chunkSizeBytes: Int
    private let fileManager = FileManager.default
    private let encoder = RoomTwinCBOREncoder()
    private let lock = NSLock()
    private var manifest: BundleManifest
    private var blobsByHash: [String: BlobRefRecord] = [:]

    public init(
        rootURL: URL,
        bundleId: String = UUID().uuidString,
        deviceProfile: DeviceCapabilityProfile? = nil,
        chunkSizeBytes: Int = RoomTwinSchema.defaultChunkSizeBytes
    ) throws {
        self.rootURL = rootURL
        self.chunkSizeBytes = max(1024, chunkSizeBytes)
        let now = ISO8601DateFormatter().string(from: Date())
        self.manifest = BundleManifest(
            bundleId: bundleId,
            createdUTC: now,
            updatedUTC: now,
            deviceProfile: deviceProfile
        )
        try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: rootURL.appendingPathComponent("blobs", isDirectory: true), withIntermediateDirectories: true)
    }

    public func setDeviceProfile(_ profile: DeviceCapabilityProfile) {
        lock.lock()
        defer { lock.unlock() }
        manifest.deviceProfile = profile
    }

    public func setGravityCalibration(_ calibration: GravityCalibrationRecord) {
        lock.lock()
        defer { lock.unlock() }
        manifest.gravityCalibration = calibration
    }

    public func addAnchorEpoch(_ epoch: AnchorEpochRecord) {
        lock.lock()
        defer { lock.unlock() }
        manifest.anchorEpochs.append(epoch)
    }

    /// Writes immutable content-addressed chunked blob with deduplication and atomic temp move.
    @discardableResult
    public func writeBlob(
        data: Data,
        kind: String,
        encoding: String,
        fileExtension: String = "bin"
    ) throws -> BlobRefRecord {
        let fullHash = SHA256Hex.hash(data)

        lock.lock()
        if let existing = blobsByHash[fullHash] {
            lock.unlock()
            return existing
        }
        lock.unlock()

        var chunkRefs: [BlobChunkRef] = []
        let total = data.count
        var offset = 0
        var chunkIndex = 0
        while offset < total || (total == 0 && chunkIndex == 0) {
            let end = min(offset + chunkSizeBytes, total)
            let chunkData = data.subdata(in: (data.startIndex + offset)..<(data.startIndex + end))
            let chunkHash = SHA256Hex.hash(chunkData)
            let shard = String(chunkHash.prefix(2))
            let relPath = "blobs/\(shard)/\(chunkHash).\(fileExtension)"
            let destURL = rootURL.appendingPathComponent(relPath)
            let dirURL = destURL.deletingLastPathComponent()
            try fileManager.createDirectory(at: dirURL, withIntermediateDirectories: true)

            if !fileManager.fileExists(atPath: destURL.path) {
                let tmpURL = dirURL.appendingPathComponent(".\(chunkHash).\(UUID().uuidString).tmp")
                try chunkData.write(to: tmpURL, options: .atomic)
                try fileManager.moveItem(at: tmpURL, to: destURL)
            }
            chunkRefs.append(BlobChunkRef(relativePath: relPath, byteCount: chunkData.count, sha256Hex: chunkHash))
            offset = end
            chunkIndex += 1
        }

        let record = BlobRefRecord(
            id: "\(kind)_\(String(fullHash.prefix(16)))",
            kind: kind,
            encoding: encoding,
            totalByteCount: total,
            sha256Hex: fullHash,
            chunks: chunkRefs
        )

        lock.lock()
        blobsByHash[fullHash] = record
        manifest.blobs.append(record)
        manifest.updatedUTC = ISO8601DateFormatter().string(from: Date())
        lock.unlock()

        return record
    }

    public func appendObservation(_ observation: ObservationRecord) {
        lock.lock()
        defer { lock.unlock() }
        manifest.observations.append(observation)
        manifest.updatedUTC = ISO8601DateFormatter().string(from: Date())
    }

    /// Atomically commits CBOR manifest after all referenced blobs are safely persisted.
    @discardableResult
    public func commit() throws -> BundleManifest {
        lock.lock()
        manifest.committed = true
        manifest.updatedUTC = ISO8601DateFormatter().string(from: Date())
        let snapshot = manifest
        lock.unlock()

        let cborData = try encoder.encode(snapshot)
        let manifestURL = rootURL.appendingPathComponent(Self.manifestFileName)
        let tmpURL = rootURL.appendingPathComponent(".\(Self.manifestFileName).\(UUID().uuidString).tmp")
        try cborData.write(to: tmpURL, options: .atomic)
        if fileManager.fileExists(atPath: manifestURL.path) {
            _ = try fileManager.replaceItemAt(manifestURL, withItemAt: tmpURL)
        } else {
            try fileManager.moveItem(at: tmpURL, to: manifestURL)
        }
        return snapshot
    }
}

public struct ObservationBundleReader: Sendable {
    public let rootURL: URL
    private let decoder = RoomTwinCBORDecoder()

    public init(rootURL: URL) {
        self.rootURL = rootURL
    }

    public func loadManifest() throws -> BundleManifest {
        let url = rootURL.appendingPathComponent(ObservationBundleWriter.manifestFileName)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ObservationBundleError.manifestMissing(url)
        }
        let data = try Data(contentsOf: url)
        return try decoder.decode(BundleManifest.self, from: data)
    }

    public func dumpManifestJSON() throws -> String {
        let url = rootURL.appendingPathComponent(ObservationBundleWriter.manifestFileName)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ObservationBundleError.manifestMissing(url)
        }
        let data = try Data(contentsOf: url)
        return try decoder.dumpPrettyJSON(from: data)
    }

    public func readBlob(id: String, manifest: BundleManifest, verify: Bool = true) throws -> Data {
        guard let blob = manifest.blobs.first(where: { $0.id == id }) else {
            throw ObservationBundleError.blobNotFound(id)
        }
        return try readBlob(blob, verify: verify)
    }

    public func readBlob(_ blob: BlobRefRecord, verify: Bool = true) throws -> Data {
        var combined = Data()
        combined.reserveCapacity(blob.totalByteCount)
        for chunk in blob.chunks {
            let url = rootURL.appendingPathComponent(chunk.relativePath)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw ObservationBundleError.missingChunk(chunk.relativePath)
            }
            let chunkData = try Data(contentsOf: url)
            if verify {
                let actual = SHA256Hex.hash(chunkData)
                guard actual == chunk.sha256Hex else {
                    throw ObservationBundleError.chunkHashMismatch(path: chunk.relativePath, expected: chunk.sha256Hex, actual: actual)
                }
            }
            combined.append(chunkData)
        }
        if verify {
            let fullActual = SHA256Hex.hash(combined)
            guard fullActual == blob.sha256Hex else {
                throw ObservationBundleError.blobHashMismatch(id: blob.id, expected: blob.sha256Hex, actual: fullActual)
            }
        }
        return combined
    }

    public func verifyAll() throws -> BundleVerificationReport {
        let manifest = try loadManifest()
        let validBlobIds = Set(manifest.blobs.map(\.id))
        for obs in manifest.observations {
            let referencedIds = [
                obs.imageBlobId, obs.rawBlobId, obs.depthBlobId, obs.confidenceBlobId, obs.imuBlobId, obs.selectedPointsBlobId,
            ].compactMap { $0 }
            for refId in referencedIds where !validBlobIds.contains(refId) {
                throw ObservationBundleError.blobNotFound(refId)
            }
        }
        var chunkCount = 0
        var totalBytes = 0
        for blob in manifest.blobs {
            let data = try readBlob(blob, verify: true)
            chunkCount += blob.chunks.count
            totalBytes += data.count
        }
        return BundleVerificationReport(
            bundleId: manifest.bundleId,
            schemaVersion: manifest.schemaVersion,
            observationCount: manifest.observations.count,
            blobCount: manifest.blobs.count,
            chunkCount: chunkCount,
            totalVerifiedBytes: totalBytes,
            committed: manifest.committed
        )
    }
}

/// Idempotent, resumable archive sync from local Hot storage to Warm/Cold external SSD directories.
/// Never places active SQLite WAL databases on external drives; syncs immutable blobs then manifest.
public enum ExternalArchiveSync {
    public static func syncBundle(
        from sourceBundleURL: URL,
        toExternalParentURL externalParentURL: URL
    ) throws -> ArchiveSyncReport {
        let fm = FileManager.default
        // Read manifest bytes once upfront so the archived manifest always matches the exact chunk set copied.
        let srcManifestURL = sourceBundleURL.appendingPathComponent(ObservationBundleWriter.manifestFileName)
        guard fm.fileExists(atPath: srcManifestURL.path) else {
            throw ObservationBundleError.manifestMissing(srcManifestURL)
        }
        let manifestSnapshotData = try Data(contentsOf: srcManifestURL)
        let manifest = try RoomTwinCBORDecoder().decode(BundleManifest.self, from: manifestSnapshotData)
        let destBundleURL = externalParentURL.appendingPathComponent("RoomTwin-\(manifest.bundleId).rtbundle", isDirectory: true)
        try fm.createDirectory(at: destBundleURL, withIntermediateDirectories: true)

        var chunksCopied = 0
        var chunksSkipped = 0
        var bytesCopied = 0

        for blob in manifest.blobs {
            for chunk in blob.chunks {
                let srcChunkURL = sourceBundleURL.appendingPathComponent(chunk.relativePath)
                let dstChunkURL = destBundleURL.appendingPathComponent(chunk.relativePath)
                try fm.createDirectory(at: dstChunkURL.deletingLastPathComponent(), withIntermediateDirectories: true)

                if fm.fileExists(atPath: dstChunkURL.path),
                    let existingData = try? Data(contentsOf: dstChunkURL),
                    SHA256Hex.hash(existingData) == chunk.sha256Hex
                {
                    chunksSkipped += 1
                    continue
                }

                let data = try Data(contentsOf: srcChunkURL)
                try writeExternalSafe(data: data, to: dstChunkURL, tempName: "tmp_\(chunk.sha256Hex.prefix(16)).part", fileManager: fm)
                chunksCopied += 1
                bytesCopied += data.count
            }
        }

        // Commit the exact manifest snapshot whose chunks were copied above.
        let dstManifestURL = destBundleURL.appendingPathComponent(ObservationBundleWriter.manifestFileName)
        try writeExternalSafe(data: manifestSnapshotData, to: dstManifestURL, tempName: "tmp_manifest.part", fileManager: fm)

        // Read-back verification on destination medium.
        let dstReader = ObservationBundleReader(rootURL: destBundleURL)
        _ = try dstReader.verifyAll()

        return ArchiveSyncReport(
            destinationURL: destBundleURL,
            chunksCopied: chunksCopied,
            chunksSkippedAlreadyVerified: chunksSkipped,
            bytesCopied: bytesCopied,
            verifiedAfterSync: true
        )
    }

    /// Writes files without dot-prefixed hidden temps, `.atomic`, or `replaceItemAt`, which
    /// frequently fail on iOS external USB drives (exFAT/FAT32 via FileProvider/livefilesd).
    private static func writeExternalSafe(data: Data, to destURL: URL, tempName: String, fileManager fm: FileManager) throws {
        let dirURL = destURL.deletingLastPathComponent()
        let tmpURL = dirURL.appendingPathComponent(tempName)
        if fm.fileExists(atPath: tmpURL.path) {
            try? fm.removeItem(at: tmpURL)
        }
        try data.write(to: tmpURL, options: [])
        if fm.fileExists(atPath: destURL.path) {
            try fm.removeItem(at: destURL)
        }
        do {
            try fm.moveItem(at: tmpURL, to: destURL)
        } catch {
            // Fallback for volumes that restrict rename: direct write then clean temp.
            try data.write(to: destURL, options: [])
            try? fm.removeItem(at: tmpURL)
        }
    }
}
