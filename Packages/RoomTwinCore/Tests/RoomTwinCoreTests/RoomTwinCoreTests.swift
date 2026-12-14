import Foundation
import Metal
import XCTest
import simd

@testable import RoomTwinCore

final class RoomTwinCoreTests: XCTestCase {
    func testCxxGravityCorrectionToggleAnd4DoFProjection() {
        let engine = GeometryEngineBridge()

        engine.applyGravityManualDelta(pitchRadians: 0.05, rollRadians: -0.04)
        var cal = engine.gravityCalibrationRecord()
        XCTAssertFalse(cal.correctionModeEnabled)
        XCTAssertEqual(cal.pitchOffsetRadians, 0, accuracy: 1e-12)
        XCTAssertEqual(cal.rollOffsetRadians, 0, accuracy: 1e-12)

        engine.setGravityCorrectionMode(true)
        engine.applyGravityManualDelta(pitchRadians: 0.05, rollRadians: -0.03)
        cal = engine.gravityCalibrationRecord()
        XCTAssertTrue(cal.correctionModeEnabled)
        XCTAssertEqual(cal.pitchOffsetRadians, 0.05, accuracy: 1e-12)
        XCTAssertEqual(cal.rollOffsetRadians, -0.03, accuracy: 1e-12)

        engine.resetGravityOffsets()
        let tiltedDown = simd_normalize(SIMD3<Double>(0.1, -0.99, 0.05))
        let q = engine.computeLevelingQuaternion(measuredGravityDown: tiltedDown)
        let leveled = q.act(tiltedDown)
        XCTAssertEqual(leveled.x, 0, accuracy: 1e-6)
        XCTAssertEqual(leveled.y, -1, accuracy: 1e-6)
        XCTAssertEqual(leveled.z, 0, accuracy: 1e-6)

        let yawExpected = 0.65
        let qYaw = simd_quatd(angle: yawExpected, axis: SIMD3<Double>(0, 1, 0))
        let pose4 = engine.projectTo4DoF(position: SIMD3<Double>(1.2, 0.5, -2.3), orientation: qYaw)
        XCTAssertEqual(pose4.translation.x, 1.2, accuracy: 1e-9)
        XCTAssertEqual(pose4.translation.z, -2.3, accuracy: 1e-9)
        XCTAssertEqual(pose4.yawRadians, yawExpected, accuracy: 1e-6)
    }

    func testFourStateClearanceAndSharedScaleCovariance() {
        let engine = GeometryEngineBridge()

        let blocked = engine.evaluateClearance1D(
            slotWidthMeters: 1.050,
            slotStdMeters: 0.002,
            objectWidthMeters: 0.990,
            objectStdMeters: 0.002,
            hasUnboundedUnknownSurface: true
        )
        XCTAssertEqual(blocked.decision, .blockedByUnknown)

        let indep = engine.evaluateClearance1D(
            slotWidthMeters: 1.000,
            slotStdMeters: 0.005,
            objectWidthMeters: 0.992,
            objectStdMeters: 0.004,
            covarianceMetersSq: 0.0,
            requiredMarginMeters: 0.002,
            hasUnboundedUnknownSurface: false,
            passThresholdProbability: 0.99
        )
        XCTAssertEqual(indep.decision, .marginalNeedsRemeasure)

        let correlated = engine.evaluateClearance1D(
            slotWidthMeters: 1.000,
            slotStdMeters: 0.005,
            objectWidthMeters: 0.992,
            objectStdMeters: 0.004,
            covarianceMetersSq: 0.000018,
            requiredMarginMeters: 0.002,
            hasUnboundedUnknownSurface: false,
            passThresholdProbability: 0.99
        )
        XCTAssertLessThan(correlated.clearanceStdDevMeters, indep.clearanceStdDevMeters)
        XCTAssertGreaterThan(correlated.passProbability, indep.passProbability)
        XCTAssertEqual(correlated.decision, .pass)
    }

    func testCBORCodableRoundTripAndJSONDump() throws {
        let manifest = BundleManifest(
            bundleId: "bundle-cbor-test",
            createdUTC: "2026-12-12T20:00:00Z",
            updatedUTC: "2026-12-12T20:01:00Z",
            gravityCalibration: GravityCalibrationRecord(
                correctionModeEnabled: true,
                pitchOffsetRadians: -0.012,
                rollOffsetRadians: 0.008,
                referenceNote: "spirit-level"
            ),
            anchorEpochs: [
                AnchorEpochRecord(epochId: "ep-1", targetId: "tag-0", sessionId: "s-1", status: .stationary)
            ],
            observations: [
                ObservationRecord(
                    id: "obs-1",
                    sessionId: "s-1",
                    epochId: "ep-1",
                    track: .arkitGuided,
                    sensorId: "wide_back",
                    monotonicTimestampSeconds: 1234.567,
                    focusLOD: .lod0ActiveFocus,
                    retentionClass: .e0CoreEvidence,
                    sharpnessScore: 0.42
                )
            ],
            committed: true
        )

        let encoded = try RoomTwinCBOREncoder().encode(manifest)
        let decoded = try RoomTwinCBORDecoder().decode(BundleManifest.self, from: encoded)
        XCTAssertEqual(decoded, manifest)

        let jsonText = try RoomTwinCBORDecoder().dumpPrettyJSON(from: encoded)
        XCTAssertTrue(jsonText.contains("bundle-cbor-test"))
        XCTAssertTrue(jsonText.contains("spirit-level"))

        // Malformed CBOR claiming huge byte-string / array / map lengths must throw cleanly, never trap.
        let hugeBytes = Data([0x5b] + Array(repeating: UInt8(0xff), count: 8))
        XCTAssertThrowsError(try CBORWire.decode(hugeBytes))
        let hugeArray = Data([0x9b] + Array(repeating: UInt8(0xff), count: 8))
        XCTAssertThrowsError(try CBORWire.decode(hugeArray))
        let hugeMap = Data([0xbb] + Array(repeating: UInt8(0xff), count: 8))
        XCTAssertThrowsError(try CBORWire.decode(hugeMap))

        // Out-of-range narrow integer (e.g. schemaVersion > UInt32.max) must throw outOfRange, not trap.
        struct NarrowBox: Decodable { let schemaVersion: UInt32 }
        let overflowCBOR = CBORWire.encode(.map([("schemaVersion", .unsignedInt(4_294_967_296))]))
        XCTAssertThrowsError(try RoomTwinCBORDecoder().decode(NarrowBox.self, from: overflowCBOR))
    }

    func testAlignedBinaryBlockRoundTripAndTamperDetection() throws {
        let depthValues: [Float] = [1.1, 2.2, 3.3, .nan, 4.4, 5.5]
        let encoded = AlignedBinaryBlock.encodeFloat32Depth(width: 3, height: 2, values: depthValues)
        XCTAssertEqual(encoded.count, AlignedBinaryHeader.headerSize + depthValues.count * MemoryLayout<Float>.stride)

        let decoded = try AlignedBinaryBlock.decodeFloat32Depth(encoded)
        XCTAssertEqual(decoded.width, 3)
        XCTAssertEqual(decoded.height, 2)
        XCTAssertEqual(decoded.values[0], 1.1, accuracy: 1e-6)
        XCTAssertTrue(decoded.values[3].isNaN)

        var tampered = encoded
        tampered[AlignedBinaryHeader.headerSize + 1] ^= 0xFF
        XCTAssertThrowsError(try AlignedBinaryBlock.decodeFloat32Depth(tampered))

        let imu = [
            IMUSampleRecord(
                timestampSeconds: 42.125,
                accelX: 0.1, accelY: -9.8, accelZ: 0.2,
                gyroX: -0.01, gyroY: 0.02, gyroZ: -0.03,
                gravityX: 0.01, gravityY: -0.99, gravityZ: 0.02
            )
        ]
        let imuBin = AlignedBinaryBlock.encodeIMUSamples(imu)
        let imuOut = try AlignedBinaryBlock.decodeIMUSamples(imuBin)
        XCTAssertEqual(imuOut, imu)

        // Malformed IMU block claiming 2 samples with only 1 sample of payload must throw (not crash).
        let oneSamplePayload = Data(repeating: 0, count: 44)
        let badIMU = AlignedBinaryBlock.encode(dtype: .imuSampleV1, shape: [2], rowStrideBytes: 44, payload: oneSamplePayload)
        XCTAssertThrowsError(try AlignedBinaryBlock.decodeIMUSamples(badIMU))
    }

    func testObservationBundleChunkingVerificationAndResumableArchiveSync() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("RoomTwinTests-\(UUID().uuidString)", isDirectory: true)
        let localURL = tmp.appendingPathComponent("local", isDirectory: true)
        let externalURL = tmp.appendingPathComponent("external", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let writer = try ObservationBundleWriter(rootURL: localURL, bundleId: "test-bundle", chunkSizeBytes: 1024)
        var bytes = [UInt8](repeating: 0, count: 4500)
        for i in 0..<bytes.count {
            let chunkIdx = i / 1024
            bytes[i] = UInt8((chunkIdx * 37 + i) & 0xFF)
        }
        let payload = Data(bytes)
        let blob1 = try writer.writeBlob(data: payload, kind: "image_heif", encoding: "heic", fileExtension: "heic")
        let blobDup = try writer.writeBlob(data: payload, kind: "image_heif", encoding: "heic", fileExtension: "heic")
        XCTAssertEqual(blob1.id, blobDup.id)
        XCTAssertEqual(blob1.chunks.count, 5)

        writer.appendObservation(
            ObservationRecord(
                id: "obs-1",
                sessionId: "sess-1",
                epochId: "ep-1",
                track: .arkitGuided,
                sensorId: "wide_back",
                monotonicTimestampSeconds: 10.5,
                imageBlobId: blob1.id
            )
        )
        _ = try writer.commit()

        let reader = ObservationBundleReader(rootURL: localURL)
        let report = try reader.verifyAll()
        XCTAssertEqual(report.blobCount, 1)
        XCTAssertEqual(report.chunkCount, 5)
        XCTAssertEqual(report.totalVerifiedBytes, 4500)
        XCTAssertTrue(report.committed)

        let sync1 = try ExternalArchiveSync.syncBundle(from: localURL, toExternalParentURL: externalURL)
        XCTAssertEqual(sync1.chunksCopied, 5)
        XCTAssertEqual(sync1.chunksSkippedAlreadyVerified, 0)
        XCTAssertTrue(sync1.verifiedAfterSync)

        let sync2 = try ExternalArchiveSync.syncBundle(from: localURL, toExternalParentURL: externalURL)
        XCTAssertEqual(sync2.chunksCopied, 0)
        XCTAssertEqual(sync2.chunksSkippedAlreadyVerified, 5)

        let firstChunkURL = localURL.appendingPathComponent(blob1.chunks[0].relativePath)
        var corrupted = try Data(contentsOf: firstChunkURL)
        corrupted[0] ^= 0xAA
        try corrupted.write(to: firstChunkURL)
        XCTAssertThrowsError(try reader.verifyAll())

        // Manifest observation referencing a missing blob ID must fail verifyAll().
        let missingRefURL = tmp.appendingPathComponent("missing-ref", isDirectory: true)
        let badWriter = try ObservationBundleWriter(rootURL: missingRefURL, bundleId: "missing-ref")
        badWriter.appendObservation(
            ObservationRecord(
                id: "obs-bad",
                sessionId: "sess-1",
                epochId: "ep-1",
                track: .arkitGuided,
                sensorId: "wide_back",
                monotonicTimestampSeconds: 1.0,
                imageBlobId: "nonexistent_blob_id"
            )
        )
        _ = try badWriter.commit()
        XCTAssertThrowsError(try ObservationBundleReader(rootURL: missingRefURL).verifyAll())
    }

    func testMetalROISharpnessComputeKernel() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU available in this test environment")
        }
        let renderer = try MetalOverlayRenderer(device: device)

        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: 64, height: 64, mipmapped: false)
        desc.usage = [.shaderRead]
        guard let flatTex = device.makeTexture(descriptor: desc), let sharpTex = device.makeTexture(descriptor: desc) else {
            XCTFail("Failed to allocate Metal test textures")
            return
        }

        let flatBytes = Array(repeating: UInt8(128), count: 64 * 64)
        var sharpBytes = Array(repeating: UInt8(0), count: 64 * 64)
        for y in 0..<64 {
            for x in 0..<64 {
                sharpBytes[y * 64 + x] = (((x / 4) + (y / 4)) % 2 == 0) ? 240 : 16
            }
        }

        let region = MTLRegionMake2D(0, 0, 64, 64)
        flatTex.replace(region: region, mipmapLevel: 0, withBytes: flatBytes, bytesPerRow: 64)
        sharpTex.replace(region: region, mipmapLevel: 0, withBytes: sharpBytes, bytesPerRow: 64)

        let roi = SIMD4<Float>(0.1, 0.1, 0.9, 0.9)
        let flatScore = try XCTUnwrap(renderer.computeROISharpness(lumaTexture: flatTex, roiNormalized: roi))
        let sharpScore = try XCTUnwrap(renderer.computeROISharpness(lumaTexture: sharpTex, roiNormalized: roi))
        XCTAssertEqual(flatScore, 0.0, accuracy: 1e-4)
        XCTAssertGreaterThan(sharpScore, 0.2)
    }
}
