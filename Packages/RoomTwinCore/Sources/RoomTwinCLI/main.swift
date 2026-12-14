import Foundation
import RoomTwinCore

@main
struct RoomTwinCLI {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let command = args.first else {
            printUsage()
            exit(1)
        }

        do {
            switch command {
            case "verify":
                guard args.count >= 2 else { throw CLIError.missingArgument("bundle_path") }
                let url = URL(fileURLWithPath: args[1])
                let report = try ObservationBundleReader(rootURL: url).verifyAll()
                print("VERIFIED OK")
                print("  bundleId      : \(report.bundleId)")
                print("  schemaVersion : \(report.schemaVersion)")
                print("  committed     : \(report.committed)")
                print("  observations  : \(report.observationCount)")
                print("  blobs         : \(report.blobCount) (\(report.chunkCount) chunks)")
                print("  totalBytes    : \(report.totalVerifiedBytes)")

            case "inspect":
                guard args.count >= 2 else { throw CLIError.missingArgument("bundle_path") }
                let url = URL(fileURLWithPath: args[1])
                let json = try ObservationBundleReader(rootURL: url).dumpManifestJSON()
                print(json)

            case "replay":
                guard args.count >= 2 else { throw CLIError.missingArgument("bundle_path") }
                let url = URL(fileURLWithPath: args[1])
                let reader = ObservationBundleReader(rootURL: url)
                let manifest = try reader.loadManifest()
                print("Replaying bundle \(manifest.bundleId) (\(manifest.observations.count) observations)...")
                for (index, obs) in manifest.observations.enumerated() {
                    var details: [String] = []
                    if let depthId = obs.depthBlobId {
                        let raw = try reader.readBlob(id: depthId, manifest: manifest, verify: true)
                        let depth = try AlignedBinaryBlock.decodeFloat32Depth(raw)
                        details.append("depth=\(depth.width)x\(depth.height)")
                    }
                    if let imuId = obs.imuBlobId {
                        let raw = try reader.readBlob(id: imuId, manifest: manifest, verify: true)
                        let imu = try AlignedBinaryBlock.decodeIMUSamples(raw)
                        details.append("imu=\(imu.count) samples")
                    }
                    if let imgId = obs.imageBlobId {
                        let raw = try reader.readBlob(id: imgId, manifest: manifest, verify: true)
                        details.append("image=\(raw.count)B")
                    }
                    if let rawId = obs.rawBlobId {
                        let raw = try reader.readBlob(id: rawId, manifest: manifest, verify: true)
                        details.append("raw=\(raw.count)B")
                    }
                    let tsText = String(format: "%.3f", obs.monotonicTimestampSeconds)
                    let summary = details.joined(separator: ", ")
                    print("[\(index)] \(obs.id) track=\(obs.track.rawValue) lod=\(obs.focusLOD.rawValue) t=\(tsText)s \(summary)")
                }

            case "self-test":
                try runSelfTest()

            default:
                printUsage()
                exit(1)
            }
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            exit(2)
        }
    }

    private static func runSelfTest() throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RoomTwinCLI-SelfTest-\(UUID().uuidString)", isDirectory: true)
        let bundleURL = tmpRoot.appendingPathComponent("local-bundle", isDirectory: true)
        let extURL = tmpRoot.appendingPathComponent("external-ssd", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let writer = try ObservationBundleWriter(rootURL: bundleURL, bundleId: "selftest-001", chunkSizeBytes: 2048)
        let depth = AlignedBinaryBlock.encodeFloat32Depth(width: 8, height: 6, values: Array(repeating: 1.75, count: 48))
        let depthBlob = try writer.writeBlob(data: depth, kind: "depth", encoding: "rtbin-f32")
        let imu = AlignedBinaryBlock.encodeIMUSamples([
            IMUSampleRecord(
                timestampSeconds: 100.0, accelX: 0, accelY: -9.81, accelZ: 0, gyroX: 0, gyroY: 0, gyroZ: 0, gravityX: 0, gravityY: -1,
                gravityZ: 0)
        ])
        let imuBlob = try writer.writeBlob(data: imu, kind: "imu", encoding: "rtbin-imu-v1")
        writer.appendObservation(
            ObservationRecord(
                id: "obs-001",
                sessionId: "sess-001",
                epochId: "epoch-001",
                track: .arkitGuided,
                sensorId: "wide_back",
                monotonicTimestampSeconds: 100.0,
                depthBlobId: depthBlob.id,
                imuBlobId: imuBlob.id
            ))
        _ = try writer.commit()

        let report = try ObservationBundleReader(rootURL: bundleURL).verifyAll()
        let syncReport = try ExternalArchiveSync.syncBundle(from: bundleURL, toExternalParentURL: extURL)
        let syncedName = syncReport.destinationURL.lastPathComponent
        print(
            "SELF-TEST PASSED: verified \(report.blobCount) blobs (\(report.totalVerifiedBytes)B), "
                + "synced \(syncReport.chunksCopied) chunks to \(syncedName)"
        )
    }

    private static func printUsage() {
        print(
            """
            RoomTwinCLI — macOS offline Observation Bundle inspector & replay verifier
            Usage:
              RoomTwinCLI verify <bundle_path>
              RoomTwinCLI inspect <bundle_path>
              RoomTwinCLI replay <bundle_path>
              RoomTwinCLI self-test
            """)
    }

    enum CLIError: Error, LocalizedError {
        case missingArgument(String)
        var errorDescription: String? {
            switch self {
            case .missingArgument(let name): return "Missing required argument: \(name)"
            }
        }
    }
}
