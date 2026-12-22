import Foundation
import RoomTwinCore
import simd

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

            case "refine":
                guard args.count >= 2 else { throw CLIError.missingArgument("bundle_path") }
                try runOfflineFactorGraphRefine(bundleURL: URL(fileURLWithPath: args[1]))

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

    private static func runOfflineFactorGraphRefine(bundleURL: URL) throws {
        let reader = ObservationBundleReader(rootURL: bundleURL)
        let manifest = try reader.loadManifest()
        let engine = GeometryEngineBridge()
        var validDepthFrames = 0
        var lastFittedShape: FittedShapeState?

        for obs in manifest.observations {
            guard let pose = obs.initialPoseWorldFromCamera else { continue }
            let camPos = SIMD3<Double>(pose.tx, pose.ty, pose.tz)

            // Prefer the persisted scoped object selection points using the same multi-shape fitter as live capture!
            if let selId = obs.selectedPointsBlobId {
                let rawSel = try reader.readBlob(id: selId, manifest: manifest, verify: true)
                let mat = try AlignedBinaryBlock.decodeFloat32Depth(rawSel)
                if mat.width == 3, mat.height >= 8 {
                    var pts: [SIMD3<Double>] = []
                    pts.reserveCapacity(mat.height)
                    var centroid = SIMD3<Double>(repeating: 0)
                    for i in 0..<mat.height {
                        let base = i * 3
                        let p = SIMD3<Double>(
                            Double(mat.values[base]), Double(mat.values[base + 1]), Double(mat.values[base + 2]))
                        pts.append(p)
                        centroid += p
                    }
                    centroid /= Double(pts.count)
                    lastFittedShape = engine.fitMultiShape(
                        worldPoints: pts,
                        seedWorldPos: centroid,
                        seedNormalWorld: SIMD3<Double>(0, 0, 1),
                        requestedKind: .auto,
                        cameraWorldPos: camPos,
                        depthNoiseMeters: 0.015
                    )
                    validDepthFrames += 1
                    continue
                }
            }

            guard let depthId = obs.depthBlobId,
                let intrinsics = obs.intrinsics,
                intrinsics.fx > 1, intrinsics.fy > 1
            else {
                continue
            }
            let raw = try reader.readBlob(id: depthId, manifest: manifest, verify: true)
            let depth = try AlignedBinaryBlock.decodeFloat32Depth(raw)
            let sx = Double(intrinsics.width) / Double(max(1, depth.width))
            let sy = Double(intrinsics.height) / Double(max(1, depth.height))

            let q = simd_quatd(ix: pose.qx, iy: pose.qy, iz: pose.qz, r: pose.qw)

            let x0 = depth.width / 4, x1 = (depth.width * 3) / 4
            let y0 = depth.height / 4, y1 = (depth.height * 3) / 4
            var pts: [SIMD3<Double>] = []
            for y in stride(from: y0, to: y1, by: max(1, (y1 - y0) / 14)) {
                for x in stride(from: x0, to: x1, by: max(1, (x1 - x0) / 14)) {
                    let z = Double(depth.values[y * depth.width + x])
                    guard z.isFinite, z >= 0.2, z <= 3.5 else { continue }
                    let u = Double(x) * sx
                    let v = Double(y) * sy
                    let local = SIMD3<Double>(
                        (u - intrinsics.cx) * z / intrinsics.fx,
                        -(v - intrinsics.cy) * z / intrinsics.fy,
                        -z
                    )
                    pts.append(camPos + q.act(local))
                }
            }
            if pts.count >= 16 {
                _ = engine.ingestDepthPoints(pts, cameraWorldPos: camPos, depthNoiseMeters: 0.015)
                validDepthFrames += 1
            }
        }

        let report = engine.refineFactorGraphFP64()
        print("OFFLINE FP64 REFINEMENT COMPLETE (\(validDepthFrames) depth frames)")
        print(
            String(
                format: "  converged=%@ iters=%d scale=%.4f±%.4f",
                report.converged ? "true" : "false",
                report.iterations,
                report.estimatedScale,
                report.scaleStdDev
            )
        )
        let reportWidthM: Double
        let reportWidthStdM: Double
        let reportHeightM: Double
        let reportHeightStdM: Double
        let depthText: String
        if let shape = lastFittedShape, shape.detectedKind == .planar {
            let isHoriz = abs(shape.planeNormalY) >= 0.5
            let oldBoxW = max(1e-4, shape.boxState.widthMeters)
            let oldBoxH = max(1e-4, isHoriz ? shape.boxState.depthMeters : shape.boxState.heightMeters)
            let newBoxH = isHoriz ? report.depthMeters : report.heightMeters
            reportWidthM = max(0.01, shape.planeWidthMeters * (report.widthMeters / oldBoxW))
            reportHeightM = max(0.01, shape.planeHeightMeters * (newBoxH / oldBoxH))
            reportWidthStdM = report.widthStdMeters
            reportHeightStdM = isHoriz ? report.depthStdMeters : report.heightStdMeters
            depthText = "unknown (single-surface)"
        } else {
            reportWidthM = report.widthMeters
            reportWidthStdM = report.widthStdMeters
            reportHeightM = report.heightMeters
            reportHeightStdM = report.heightStdMeters
            if let shape = lastFittedShape, !shape.depthObserved {
                depthText = "unknown (single-surface)"
            } else {
                depthText = String(format: "%.1f±%.1fmm", report.depthMeters * 1000, report.depthStdMeters * 1000)
            }
        }
        print(
            String(
                format: "  W=%.1f±%.1fmm  H=%.1f±%.1fmm  D=%@",
                reportWidthM * 1000, reportWidthStdM * 1000,
                reportHeightM * 1000, reportHeightStdM * 1000,
                depthText
            )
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
              RoomTwinCLI refine <bundle_path>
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
