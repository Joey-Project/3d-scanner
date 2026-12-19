import Foundation
import Metal
import XCTest
import simd

@testable import RoomTwinCore

final class RoomTwinCoreTests: XCTestCase {
    func testCxxGravityCorrectionToggleAnd4DoFProjection() {
        let engine = GeometryEngineBridge()

        // Delta should be ignored when gravity correction mode is OFF.
        engine.applyGravityManualDelta(pitchRadians: 0.05, rollRadians: -0.04)
        var cal = engine.gravityCalibrationRecord()
        XCTAssertFalse(cal.correctionModeEnabled)
        XCTAssertEqual(cal.pitchOffsetRadians, 0, accuracy: 1e-12)
        XCTAssertEqual(cal.rollOffsetRadians, 0, accuracy: 1e-12)

        // Enabling the dedicated switch allows manual pitch/roll gravity adjustments only.
        engine.setGravityCorrectionMode(true)
        engine.applyGravityManualDelta(pitchRadians: 0.05, rollRadians: -0.03)
        cal = engine.gravityCalibrationRecord()
        XCTAssertTrue(cal.correctionModeEnabled)
        XCTAssertEqual(cal.pitchOffsetRadians, 0.05, accuracy: 1e-12)
        XCTAssertEqual(cal.rollOffsetRadians, -0.03, accuracy: 1e-12)

        // Leveling quaternion aligns measured gravity vector to canonical (0, -1, 0).
        engine.resetGravityOffsets()
        let tiltedDown = simd_normalize(SIMD3<Double>(0.1, -0.99, 0.05))
        let q = engine.computeLevelingQuaternion(measuredGravityDown: tiltedDown)
        let leveled = q.act(tiltedDown)
        XCTAssertEqual(leveled.x, 0, accuracy: 1e-6)
        XCTAssertEqual(leveled.y, -1, accuracy: 1e-6)
        XCTAssertEqual(leveled.z, 0, accuracy: 1e-6)

        // 4-DoF projection preserves translation and yaw while stripping pitch/roll.
        let yawExpected = 0.65
        let qYaw = simd_quatd(angle: yawExpected, axis: SIMD3<Double>(0, 1, 0))
        let pose4 = engine.projectTo4DoF(position: SIMD3<Double>(1.2, 0.5, -2.3), orientation: qYaw)
        XCTAssertEqual(pose4.translation.x, 1.2, accuracy: 1e-9)
        XCTAssertEqual(pose4.translation.z, -2.3, accuracy: 1e-9)
        XCTAssertEqual(pose4.yawRadians, yawExpected, accuracy: 1e-6)
    }

    func testFourStateClearanceAndSharedScaleCovariance() {
        let engine = GeometryEngineBridge()

        // Blocked by unbounded unknown surface must never report Pass.
        let blocked = engine.evaluateClearance1D(
            slotWidthMeters: 1.050,
            slotStdMeters: 0.002,
            objectWidthMeters: 0.990,
            objectStdMeters: 0.002,
            hasUnboundedUnknownSurface: true
        )
        XCTAssertEqual(blocked.decision, .blockedByUnknown)

        // Marginal case without covariance becomes higher confidence when positive shared-scale covariance cancels common error.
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
            covarianceMetersSq: 0.000018,  // strong positive shared-scale correlation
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

        let hugeBytes = Data([0x5b] + Array(repeating: UInt8(0xff), count: 8))
        XCTAssertThrowsError(try CBORWire.decode(hugeBytes))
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

        // Flip a payload byte and confirm SHA-256 verification catches corruption.
        var tampered = encoded
        tampered[AlignedBinaryHeader.headerSize + 1] ^= 0xFF
        XCTAssertThrowsError(try AlignedBinaryBlock.decodeFloat32Depth(tampered))

        // IMU round-trip
        let imu = [
            IMUSampleRecord(
                timestampSeconds: 42.125, accelX: 0.1, accelY: -9.8, accelZ: 0.2, gyroX: -0.01, gyroY: 0.02, gyroZ: -0.03, gravityX: 0.01,
                gravityY: -0.99, gravityZ: 0.02)
        ]
        let imuBin = AlignedBinaryBlock.encodeIMUSamples(imu)
        let imuOut = try AlignedBinaryBlock.decodeIMUSamples(imuBin)
        XCTAssertEqual(imuOut, imu)
    }

    func testObservationBundleChunkingVerificationAndResumableArchiveSync() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("RoomTwinTests-\(UUID().uuidString)", isDirectory: true)
        let localURL = tmp.appendingPathComponent("local", isDirectory: true)
        let externalURL = tmp.appendingPathComponent("external", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // Force multi-chunk split with 1024-byte unique chunks.
        let writer = try ObservationBundleWriter(rootURL: localURL, bundleId: "test-bundle", chunkSizeBytes: 1024)
        var bytes = [UInt8](repeating: 0, count: 4500)
        for i in 0..<bytes.count {
            let chunkIdx = i / 1024
            bytes[i] = UInt8((chunkIdx * 37 + i) & 0xFF)
        }
        let payload = Data(bytes)
        let blob1 = try writer.writeBlob(data: payload, kind: "image_heif", encoding: "heic", fileExtension: "heic")
        // Deduplication check: identical payload returns existing blob without duplicating chunks.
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
            ))
        _ = try writer.commit()

        let reader = ObservationBundleReader(rootURL: localURL)
        let report = try reader.verifyAll()
        XCTAssertEqual(report.blobCount, 1)
        XCTAssertEqual(report.chunkCount, 5)
        XCTAssertEqual(report.totalVerifiedBytes, 4500)
        XCTAssertTrue(report.committed)

        // First sync copies all 5 chunks.
        let sync1 = try ExternalArchiveSync.syncBundle(from: localURL, toExternalParentURL: externalURL)
        XCTAssertEqual(sync1.chunksCopied, 5)
        XCTAssertEqual(sync1.chunksSkippedAlreadyVerified, 0)
        XCTAssertTrue(sync1.verifiedAfterSync)

        // Second sync skips all already-verified chunks (idempotent resume).
        let sync2 = try ExternalArchiveSync.syncBundle(from: localURL, toExternalParentURL: externalURL)
        XCTAssertEqual(sync2.chunksCopied, 0)
        XCTAssertEqual(sync2.chunksSkippedAlreadyVerified, 5)

        // Corrupting a chunk on disk must fail verification.
        let firstChunkURL = localURL.appendingPathComponent(blob1.chunks[0].relativePath)
        var corrupted = try Data(contentsOf: firstChunkURL)
        corrupted[0] ^= 0xAA
        try corrupted.write(to: firstChunkURL)
        XCTAssertThrowsError(try reader.verifyAll())
    }

    func testMetalROISharpnessComputeKernel() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU available in this test environment")
        }
        let renderer = try MetalOverlayRenderer(device: device)

        // Build two 64x64 luma textures: flat (blurry) vs checkerboard (sharp).
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: 64, height: 64, mipmapped: false)
        desc.usage = [.shaderRead]
        guard let flatTex = device.makeTexture(descriptor: desc),
            let sharpTex = device.makeTexture(descriptor: desc)
        else {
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

    func testS1IncrementalPrimitiveFusionHypothesisTrimAndRulerInjection() {
        let engine = GeometryEngineBridge()

        // Generate synthetic 0.60 x 0.80 x 0.40 m cabinet centered at (0, 0, -1.2)
        func sampleBox(center: SIMD3<Double>, size: SIMD3<Double>, jitter: Double = 0.002) -> [SIMD3<Double>] {
            var pts: [SIMD3<Double>] = []
            let hx = size.x * 0.5, hy = size.y * 0.5, hz = size.z * 0.5
            for ix in 0..<5 {
                for iy in 0..<5 {
                    let fx = (Double(ix) / 4.0) * 2.0 - 1.0
                    let fy = (Double(iy) / 4.0) * 2.0 - 1.0
                    let j = Double((ix + iy) % 2 == 0 ? 1 : -1) * jitter
                    pts.append(center + SIMD3(fx * hx, fy * hy, hz + j))  // Front (+Z)
                    pts.append(center + SIMD3(hx + j, fy * hy, fx * hz))  // Right (+X)
                    pts.append(center + SIMD3(-hx - j, fy * hy, fx * hz))  // Left (-X)
                    pts.append(center + SIMD3(fx * hx, hy + j, fy * hz))  // Top (+Y)
                    pts.append(center + SIMD3(fx * hx, -hy - j, fy * hz))  // Bottom (-Y)
                    pts.append(center + SIMD3(fx * hx, fy * hy, -hz - j))  // Back (-Z)
                }
            }
            return pts
        }

        let center = SIMD3<Double>(0.0, 0.0, -1.2)
        let pts = sampleBox(center: center, size: SIMD3(0.60, 0.80, 0.40))

        // View 1: Front-right view — Front (+Z) and Right (+X) should become Observed; Back (-Z) stays Inferred!
        let snap1 = engine.ingestDepthPoints(pts, cameraWorldPos: SIMD3(0.8, 0.2, 0.0), depthNoiseMeters: 0.015)
        XCTAssertTrue(snap1.initialized)
        XCTAssertEqual(snap1.widthMeters, 0.60, accuracy: 0.04)
        XCTAssertEqual(snap1.heightMeters, 0.80, accuracy: 0.04)
        let backFace1 = snap1.faces.first { $0.face == .backNegZ }
        let frontFace1 = snap1.faces.first { $0.face == .frontPosZ }
        XCTAssertEqual(frontFace1?.observability, .observed)
        XCTAssertEqual(backFace1?.observability, .inferred)
        XCTAssertFalse(snap1.hasUnboundedUnknownFace)

        // View 2: Front-left view — widens baseline, shrinks widthStd!
        let snap2 = engine.ingestDepthPoints(pts, cameraWorldPos: SIMD3(-0.9, 0.3, -0.1), depthNoiseMeters: 0.015)
        XCTAssertLessThan(snap2.widthStdMeters, snap1.widthStdMeters)
        XCTAssertGreaterThanOrEqual(snap2.distinctViewBins, 2)

        // Setting Back face to UnboundedUnknown must flag hasUnboundedUnknownFace.
        let snapUnknown = engine.setFaceHypothesis(face: .backNegZ, hypothesis: .unboundedUnknown)
        XCTAssertTrue(snapUnknown.hasUnboundedUnknownFace)

        // Setting Back face to Protruding +30mm increases depth and clears unknown block.
        let snapProtrude = engine.setFaceHypothesis(face: .backNegZ, hypothesis: .protruding, offsetMeters: 0.03)
        XCTAssertFalse(snapProtrude.hasUnboundedUnknownFace)
        XCTAssertGreaterThan(snapProtrude.depthMeters, snap2.depthMeters + 0.025)

        // Manual ruler measurement on Width (axis 0) collapses widthStd to ~1mm and marks UserMeasured.
        let snapRuler = engine.applyManualDimension(axis: 0, measuredMeters: 0.605, instrumentStdMeters: 0.001)
        XCTAssertEqual(snapRuler.widthMeters, 0.605, accuracy: 1e-4)
        XCTAssertLessThanOrEqual(snapRuler.widthStdMeters, 0.002)
        XCTAssertEqual(snapRuler.faces.first { $0.face == .rightPosX }?.observability, .userMeasured)

        // 3D trim on Top (-20mm) reduces height by ~20mm.
        let snapTrim = engine.trimFace(.topPosY, deltaMeters: -0.02)
        XCTAssertEqual(snapTrim.heightMeters, snapRuler.heightMeters - 0.02, accuracy: 1e-4)

        // Overlay builder: default `.hidden` mode hides occluded back edges, while `.dashed` / `.xray` include them.
        let camFront = SIMD3<Float>(0, 0, 1.0)
        let overlayHidden = PrimitiveOverlayGeometryBuilder.build(
            primitive: snapUnknown,
            cameraWorldPosition: camFront,
            hiddenLineMode: .hidden,
            surfaceReticle: SurfaceReticleState(
                worldPosition: SIMD3<Float>(0, 0, -1.0), worldNormal: SIMD3<Float>(0, 1, 0), isSnappedToPlane: true),
            sampledWorldPoints: [SIMD3<Float>(0, 0, -1.2)],
            showSampledPoints: false,
            showUncertaintyShell: false
        )
        let overlayDashed = PrimitiveOverlayGeometryBuilder.build(
            primitive: snapUnknown,
            cameraWorldPosition: camFront,
            hiddenLineMode: .dashed,
            sampledWorldPoints: [SIMD3<Float>(0, 0, -1.2)],
            showSampledPoints: true,
            showUncertaintyShell: false,
            virtualSlotWidthMeters: 0.65,
            virtualSlotDecision: .blockedByUnknown
        )
        // Hidden mode suppresses back-interior edges and debug points (only reticle center dot remains).
        XCTAssertEqual(overlayHidden.pointVertices.count, 1)
        XCTAssertEqual(overlayDashed.pointVertices.count, 1)
        // Dashed back edges + back-face hatching + slot walls produce strictly more line vertices than clean visible-only mode.
        let hiddenBoxOnly = PrimitiveOverlayGeometryBuilder.build(
            primitive: snapUnknown,
            cameraWorldPosition: camFront,
            hiddenLineMode: .hidden,
            showUncertaintyShell: false
        )
        XCTAssertLessThan(hiddenBoxOnly.lineVertices.count, overlayDashed.lineVertices.count)
    }

    func testS1AutoCaptureStateMachineAndPersonalAssetStore() throws {
        let sm = AutoCaptureStateMachine()
        sm.requiredHoldSeconds = 0.30
        sm.cooldownSeconds = 1.0

        let target = SIMD3<Double>(0, 0, -1.2)
        let cam1 = SIMD3<Double>(0, 0, 0)

        // First evaluation starts stabilising
        let e1 = sm.evaluate(
            enabled: true, timestamp: 10.0, sharpnessScore: 30, gyroMagnitudeRadPerSec: 0.1, cameraPos: cam1, targetCenter: target,
            hasValidDepthInROI: true)
        XCTAssertEqual(e1.phase, .stabilising)
        XCTAssertFalse(e1.shouldTriggerCapture)

        // After holding >= 0.30s, triggers capture
        let e2 = sm.evaluate(
            enabled: true, timestamp: 10.35, sharpnessScore: 30, gyroMagnitudeRadPerSec: 0.1, cameraPos: cam1, targetCenter: target,
            hasValidDepthInROI: true)
        XCTAssertTrue(e2.shouldTriggerCapture)
        sm.markCaptureFinished(accepted: true, cameraPos: cam1, viewDir: cam1 - target, timestamp: 10.4)

        // Same viewpoint after cooldown must ask user to shift for new baseline
        let eSame = sm.evaluate(
            enabled: true, timestamp: 12.0, sharpnessScore: 30, gyroMagnitudeRadPerSec: 0.1, cameraPos: cam1, targetCenter: target,
            hasValidDepthInROI: true)
        XCTAssertEqual(eSame.phase, .aligning)
        XCTAssertFalse(eSame.shouldTriggerCapture)

        // Moving 25cm sideways unlocks next capture
        let cam2 = SIMD3<Double>(0.25, 0, 0)
        let eMoved = sm.evaluate(
            enabled: true, timestamp: 12.1, sharpnessScore: 30, gyroMagnitudeRadPerSec: 0.1, cameraPos: cam2, targetCenter: target,
            hasValidDepthInROI: true)
        XCTAssertEqual(eMoved.phase, .stabilising)

        // PersonalAssetStore CBOR round-trip
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("RoomTwinAssets-\(UUID().uuidString).cbor")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = PersonalAssetStore(fileURL: tmp)

        let engine = GeometryEngineBridge()
        engine.initializeActivePrimitive(centerWorld: target, yawRadians: 0, extentsMeters: SIMD3(0.5, 0.7, 0.35))
        let asset = PersonalObjectAsset(
            name: "Desk Drawer Unit",
            category: "cabinet",
            rigidity: .articulated,
            isReferenceItem: true,
            primitive: engine.activePrimitiveState(),
            articulatedSwingMeters: 0.30
        )
        try store.upsert(asset)
        let loaded = try store.loadAll()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded[0].name, "Desk Drawer Unit")
        XCTAssertEqual(loaded[0].rigidity, .articulated)
        XCTAssertEqual(loaded[0].articulatedSwingMeters, 0.30, accuracy: 1e-6)
    }

    func testS1RulerCalibrationProvenanceRelocalizationAndFlatness() throws {
        let presets = CalibrationTargetRecord.defaultEverydayPresets()
        let masterRuler = try XCTUnwrap(presets.first { $0.id == "preset-steel-ruler-300" })
        // Child AprilTag calibrated using the master steel ruler shares provenance root!
        let derivedTag = CalibrationTargetRecord(
            id: "derived-tag-100",
            name: "AprilTag calibrated by 30cm ruler",
            kind: .printedAprilTag,
            nominalLengthMeters: 0.100,
            measuredLengthMeters: 0.1005,
            thicknessOffsetMeters: 0.0002,
            toleranceMeters: 0.0005,
            parentScaleToolId: masterRuler.id
        )
        let allTools = presets + [derivedTag]

        // 1. Solve ruler scale with thickness compensation: raw span 285mm vs true 300mm (~1.05x)
        let solMaster = try XCTUnwrap(
            RulerCalibrationSolver.solve(
                pointAWorld: SIMD3<Double>(-0.1425, 0.0, -1.0),
                pointBWorld: SIMD3<Double>(0.1425, 0.0, -1.0),
                cameraWorldPos: SIMD3<Double>(0.0, 0.0, 0.0),
                tool: masterRuler,
                allTools: allTools
            ))
        XCTAssertGreaterThan(solMaster.scaleFactor, 1.04)
        XCTAssertEqual(solMaster.provenanceRootId, masterRuler.id)

        let solDerived = try XCTUnwrap(
            RulerCalibrationSolver.solve(
                pointAWorld: SIMD3<Double>(-0.05, 0.0, -1.0),
                pointBWorld: SIMD3<Double>(0.05, 0.0, -1.0),
                cameraWorldPos: SIMD3<Double>(0.0, 0.0, 0.0),
                tool: derivedTag,
                allTools: allTools
            ))
        XCTAssertEqual(solDerived.provenanceRootId, masterRuler.id)
        XCTAssertEqual(solDerived.provenanceRootHash, solMaster.provenanceRootHash)

        // 2. Apply scale once -> shrinks std; applying second tool with SAME provenance root must NOT double-shrink std!
        let engine = GeometryEngineBridge()
        var pts: [SIMD3<Double>] = []
        for ix in 0..<5 {
            for iy in 0..<5 {
                let fx = (Double(ix) / 4.0) * 0.60 - 0.30
                let fy = (Double(iy) / 4.0) * 0.80 - 0.40
                pts.append(SIMD3(fx, fy, -1.0))
                pts.append(SIMD3(0.30, fy, -1.2 + fx * 0.5))
                pts.append(SIMD3(-0.30, fy, -1.2 + fx * 0.5))
            }
        }
        let s0 = engine.ingestDepthPoints(pts, cameraWorldPos: SIMD3(0.8, 0.1, 0.0), depthNoiseMeters: 0.020)
        let s1 = engine.applyScaleCalibration(
            scaleFactor: solMaster.scaleFactor,
            relativeScaleStd: solMaster.relativeScaleStd,
            provenanceRootHash: solMaster.provenanceRootHash
        )
        XCTAssertLessThan(s1.widthStdMeters, s0.widthStdMeters)
        let s2 = engine.applyScaleCalibration(
            scaleFactor: 1.0,
            relativeScaleStd: solDerived.relativeScaleStd,
            provenanceRootHash: solDerived.provenanceRootHash
        )
        XCTAssertEqual(s2.widthStdMeters, s1.widthStdMeters, accuracy: 1e-9)

        // 3. 4-DoF manual relocalization shift
        let shifted = engine.shiftPrimitive4DoF(deltaWorld: SIMD3(0.10, 0.0, -0.05), deltaYawRadians: 0.25)
        XCTAssertEqual(shifted.centerX, s2.centerX + 0.10, accuracy: 1e-6)
        XCTAssertEqual(shifted.yawRadians, s2.yawRadians + 0.25, accuracy: 1e-6)

        // 4. Side-profile flatness check detects a +25mm door handle protrusion on Front (+Z)
        let flatEngine = GeometryEngineBridge()
        flatEngine.initializeActivePrimitive(centerWorld: SIMD3(0, 0, -1.2), yawRadians: 0, extentsMeters: SIMD3(0.6, 0.8, 0.4))
        var frontPts: [SIMD3<Double>] = []
        for i in 0..<12 {
            frontPts.append(SIMD3(-0.2 + Double(i) * 0.035, 0.0, -1.000))  // flat front at z=-1.0
        }
        frontPts.append(SIMD3(0.0, 0.05, -0.975))  // +25mm handle bump protruding toward camera
        let flatRes = flatEngine.evaluateFaceFlatness(face: .frontPosZ, worldPoints: frontPts)
        XCTAssertGreaterThanOrEqual(flatRes.sampleCount, 12)
        XCTAssertEqual(flatRes.maxProtrusionMeters, 0.025, accuracy: 0.002)
        XCTAssertTrue(flatRes.hasSignificantBump)

        // 5. Toolkit CBOR persistence round-trip
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("RoomTwinToolkit-\(UUID().uuidString).cbor")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let tkStore = CalibrationToolkitStore(fileURL: tmp)
        try tkStore.upsert(derivedTag)
        let loadedTools = try tkStore.loadAll()
        XCTAssertTrue(loadedTools.contains { $0.id == derivedTag.id && $0.parentScaleToolId == masterRuler.id })
    }

    func testS1MultiShapeFittingDoorPlanarGrowthAndCylinderDetection() {
        let engine = GeometryEngineBridge()
        let cam = SIMD3<Double>(0.0, 0.2, 0.5)

        // 1. Planar Door Growth: start with half-scanned door (0.9m x 1.0m), then expand to full door (0.9m x 2.0m)!
        var halfDoorPts: [SIMD3<Double>] = []
        for ix in 0..<8 {
            for iy in 0..<8 {
                let x = -0.45 + (Double(ix) / 7.0) * 0.90
                let y = -0.50 + (Double(iy) / 7.0) * 1.00
                halfDoorPts.append(SIMD3(x, y, -1.5))
            }
        }
        let halfFit = engine.fitMultiShape(
            worldPoints: halfDoorPts,
            seedWorldPos: SIMD3(0, 0, -1.5),
            seedNormalWorld: SIMD3(0, 0, 1),
            requestedKind: .auto,
            cameraWorldPos: cam
        )
        XCTAssertEqual(halfFit.detectedKind, .planar)
        XCTAssertEqual(halfFit.planeWidthMeters, 0.90, accuracy: 0.05)
        XCTAssertEqual(halfFit.planeHeightMeters, 1.00, accuracy: 0.06)

        // Pan camera down/up across rest of door -> plane dynamically grows to ~2.0m!
        var fullDoorPts = halfDoorPts
        for ix in 0..<8 {
            for iy in 0..<8 {
                let x = -0.45 + (Double(ix) / 7.0) * 0.90
                let y = 0.50 + (Double(iy) / 7.0) * 1.00
                fullDoorPts.append(SIMD3(x, y, -1.5))
            }
        }
        let fullFit = engine.fitMultiShape(
            worldPoints: fullDoorPts,
            seedWorldPos: SIMD3(0, 0, -1.5),
            seedNormalWorld: SIMD3(0, 0, 1),
            requestedKind: .auto,
            cameraWorldPos: cam
        )
        XCTAssertEqual(fullFit.detectedKind, .planar)
        XCTAssertEqual(fullFit.planeHeightMeters, 2.00, accuracy: 0.08)
        XCTAssertFalse(fullFit.depthObserved)
        XCTAssertEqual(fullFit.depthMeters, 0.0, accuracy: 1e-9)

        // 1b. Closed door with protruding +65mm door handle & tilted initial seed normal must STILL detect Planar (no fake depth!)
        var doorWithHandle = fullDoorPts
        for i in 0..<8 {
            doorWithHandle.append(SIMD3(0.32 + Double(i) * 0.01, 0.0, -1.435))  // +65mm handle protruding out from z=-1.5
        }
        let tiltedSeedNormal = simd_normalize(SIMD3<Double>(0.22, 0.18, 0.95))
        let handleDoorFit = engine.fitMultiShape(
            worldPoints: doorWithHandle,
            seedWorldPos: SIMD3(0, 0, -1.5),
            seedNormalWorld: tiltedSeedNormal,
            requestedKind: .auto,
            cameraWorldPos: cam
        )
        XCTAssertEqual(handleDoorFit.detectedKind, .planar)
        XCTAssertFalse(handleDoorFit.depthObserved)
        XCTAssertEqual(handleDoorFit.depthMeters, 0.0, accuracy: 1e-9)
        XCTAssertEqual(handleDoorFit.planeWidthMeters, 0.90, accuracy: 0.06)
        XCTAssertEqual(handleDoorFit.planeHeightMeters, 2.00, accuracy: 0.08)

        // 2. Cylinder auto-detection: vertical round column / stool (R = 0.20m, H = 0.70m)
        var cylPts: [SIMD3<Double>] = []
        let cylCenter = SIMD3<Double>(0.0, 0.0, -1.2)
        for iy in 0..<6 {
            let y = -0.35 + (Double(iy) / 5.0) * 0.70
            for ia in 0..<24 {
                let a = (Double(ia) / 24.0) * 2.0 * Double.pi
                cylPts.append(cylCenter + SIMD3(cos(a) * 0.20, y, sin(a) * 0.20))
            }
        }
        let cylFit = engine.fitMultiShape(
            worldPoints: cylPts,
            seedWorldPos: SIMD3(0, 0, -1.0),
            seedNormalWorld: SIMD3(0, 0, 1),
            requestedKind: .auto,
            cameraWorldPos: cam
        )
        XCTAssertEqual(cylFit.detectedKind, .cylinder)
        XCTAssertEqual(cylFit.cylinderRadiusMeters, 0.20, accuracy: 0.015)
        XCTAssertEqual(cylFit.cylinderHeightMeters, 0.70, accuracy: 0.04)

        // 3. Cylinder overlay builds clean 36-segment rings with occluded back arc hidden in `.hidden` mode
        let cylHidden = PrimitiveOverlayGeometryBuilder.build(
            primitive: cylFit.boxState,
            fittedShape: cylFit,
            cameraWorldPosition: SIMD3<Float>(0, 0, 1.0),
            hiddenLineMode: .hidden,
            showUncertaintyShell: false
        )
        let cylXray = PrimitiveOverlayGeometryBuilder.build(
            primitive: cylFit.boxState,
            fittedShape: cylFit,
            cameraWorldPosition: SIMD3<Float>(0, 0, 1.0),
            hiddenLineMode: .xray,
            showUncertaintyShell: false
        )
        XCTAssertGreaterThan(cylHidden.overlayUnoccludedLineVertices.count, 30)
        XCTAssertLessThan(cylHidden.overlayUnoccludedLineVertices.count, cylXray.overlayUnoccludedLineVertices.count)
    }

    func testS1FP64FactorGraphHuberOutlierRejectionAndAnalyticalCovariance() {
        let engine = GeometryEngineBridge()
        engine.initializeActivePrimitive(centerWorld: SIMD3(0, 0, -1.2), yawRadians: 0, extentsMeters: SIMD3(0.60, 0.80, 0.40))

        // Feed consistent front/right face observations PLUS a huge +150mm shadow/edge-bleed outlier on Right (+X)
        let faceObs: [FactorGraphFaceInput] = [
            FactorGraphFaceInput(face: .rightPosX, measuredCoordMeters: 0.302, stdDevMeters: 0.008, huberDeltaMeters: 0.02),
            FactorGraphFaceInput(face: .rightPosX, measuredCoordMeters: 0.299, stdDevMeters: 0.008, huberDeltaMeters: 0.02),
            FactorGraphFaceInput(face: .rightPosX, measuredCoordMeters: 0.301, stdDevMeters: 0.008, huberDeltaMeters: 0.02),
            // +150mm shadow/edge-bleed outlier on Right (+X)
            FactorGraphFaceInput(face: .rightPosX, measuredCoordMeters: 0.450, stdDevMeters: 0.008, huberDeltaMeters: 0.02),
            FactorGraphFaceInput(face: .leftNegX, measuredCoordMeters: -0.300, stdDevMeters: 0.008, huberDeltaMeters: 0.02),
            FactorGraphFaceInput(face: .leftNegX, measuredCoordMeters: -0.301, stdDevMeters: 0.008, huberDeltaMeters: 0.02),
        ]

        // Authoritative ruler scale factor 1.04x + duplicate derived tool sharing provenance root hash 42
        let scaleObs: [FactorGraphScaleInput] = [
            FactorGraphScaleInput(measuredScale: 1.04, relativeStdDev: 0.003, provenanceRootHash: 42),
            FactorGraphScaleInput(measuredScale: 1.04, relativeStdDev: 0.003, provenanceRootHash: 42),
        ]

        let report = engine.refineFactorGraphFP64(faceObservations: faceObs, lengthObservations: [], scaleObservations: scaleObs)
        XCTAssertTrue(report.converged)
        XCTAssertGreaterThanOrEqual(report.outlierCount, 1)
        XCTAssertEqual(report.estimatedScale, 1.04, accuracy: 0.008)
        // Expected scaled width ~ 0.60 * 1.04 = 0.624m (must NOT be pulled to 0.75m by the +150mm outlier!)
        XCTAssertEqual(report.widthMeters, 0.624, accuracy: 0.025)
        XCTAssertLessThan(report.widthStdMeters, 0.015)
        // Shared scale induces positive analytical cross-covariance between Width and Height!
        XCTAssertGreaterThan(report.covWidthHeightMetersSq, 0.0)
    }

    func testShadowInvariantMetalSharpnessKernel() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU available")
        }
        let renderer = try MetalOverlayRenderer(device: device)
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: 64, height: 64, mipmapped: false)
        desc.usage = [.shaderRead]
        guard let brightTex = device.makeTexture(descriptor: desc), let shadowTex = device.makeTexture(descriptor: desc) else {
            XCTFail("Failed to allocate test textures")
            return
        }

        // Same textured surface under bright light vs 50% darker cast user shadow!
        var brightBytes = Array(repeating: UInt8(0), count: 64 * 64)
        var shadowBytes = Array(repeating: UInt8(0), count: 64 * 64)
        for y in 0..<64 {
            for x in 0..<64 {
                let hi = (((x / 4) + (y / 4)) % 2 == 0)
                brightBytes[y * 64 + x] = hi ? 220 : 120
                shadowBytes[y * 64 + x] = hi ? 110 : 60
            }
        }
        let region = MTLRegionMake2D(0, 0, 64, 64)
        brightTex.replace(region: region, mipmapLevel: 0, withBytes: brightBytes, bytesPerRow: 64)
        shadowTex.replace(region: region, mipmapLevel: 0, withBytes: shadowBytes, bytesPerRow: 64)

        let roi = SIMD4<Float>(0.1, 0.1, 0.9, 0.9)
        let brightScore = try XCTUnwrap(renderer.computeROISharpness(lumaTexture: brightTex, roiNormalized: roi))
        let shadowScore = try XCTUnwrap(renderer.computeROISharpness(lumaTexture: shadowTex, roiNormalized: roi))
        XCTAssertGreaterThan(shadowScore, 0.12)
        // Log-luma contrast keeps shadowed sharpness within 20% of bright sharpness despite 2x luminance drop.
        XCTAssertLessThan(abs(brightScore - shadowScore) / max(1e-4, brightScore), 0.20)
    }

    func testS2RoomLODChangeDetectionAndThreeTierSubmapFallback() throws {
        // 1. Focus-ROI LOD 0/1/2 assignment & non-rigid anchor isolation
        let sofa = RoomObjectInstance(
            id: "sofa", assetId: "a1", name: "沙发", roomId: "living", rigidity: .static, widthMeters: 2.0, heightMeters: 0.85,
            depthMeters: 0.90)
        let door = RoomObjectInstance(
            id: "door", assetId: "a2", name: "入户门", roomId: "living", rigidity: .articulated, widthMeters: 0.90, heightMeters: 2.05,
            depthMeters: 0.06,
            swingClearanceMeters: 0.85, swingOpenEnabled: true)
        let curtain = RoomObjectInstance(
            id: "curtain", assetId: "a3", name: "窗帘", roomId: "living", rigidity: .soft, widthMeters: 1.8, heightMeters: 2.4,
            depthMeters: 0.15)
        let bed = RoomObjectInstance(
            id: "bed", assetId: "a4", name: "床", roomId: "bedroom", rigidity: .static, widthMeters: 1.8, heightMeters: 0.55,
            depthMeters: 2.0)

        let lodAssigned = RoomLODManager.assignLODs(
            instances: [sofa, door, curtain, bed], activeFocusInstanceId: "sofa", activeRoomId: "living")
        XCTAssertEqual(lodAssigned.first { $0.id == "sofa" }?.focusLOD, .lod0ActiveFocus)
        XCTAssertEqual(lodAssigned.first { $0.id == "door" }?.focusLOD, .lod1RoomContext)
        XCTAssertEqual(lodAssigned.first { $0.id == "bed" }?.focusLOD, .lod2Background)

        let rigidAnchors = RoomLODManager.rigidLocalizationAnchors(from: lodAssigned, inRoomId: "living")
        XCTAssertEqual(rigidAnchors.map(\.id), ["sofa"])  // door (.articulated) & curtain (.soft) strictly excluded!

        // 2. ChangeDetectionEngine flags hinged door rotation as `.markArticulated`
        let change = try XCTUnwrap(
            ChangeDetectionEngine.detectChange(previous: door, newPositionWorld: SIMD3(0.05, 0, 0.04), newYawRadians: 0.65)
        )
        XCTAssertEqual(change.suggestedChoice, .markArticulated)

        // 3. 3-Tier Submap Registration Fallback Ladder
        let gt = Transform4DoF(tx: 1.2, ty: 0.0, tz: -0.5, yawRadians: 0.52)
        let worldPts: [SIMD3<Double>] = [SIMD3(0, 0, 0), SIMD3(2, 0, 0), SIMD3(2, 0, 2), SIMD3(0, 0, 2)]
        let invYaw = -gt.yawRadians
        let invRot: (SIMD3<Double>) -> SIMD3<Double> = { p in
            let d = p - SIMD3(gt.tx, gt.ty, gt.tz)
            return SIMD3(cos(invYaw) * d.x + sin(invYaw) * d.z, d.y, -sin(invYaw) * d.x + cos(invYaw) * d.z)
        }
        let worldAnchors = worldPts.enumerated().map { idx, p in
            RigidAnchorObservation(anchorId: "w\(idx)", position: p)
        }
        // Include 3 static stationary anchors + 1 moved anchor (epochStatus = .moved) + 1 articulated door
        var submapAnchors = worldPts.prefix(3).enumerated().map { idx, p in
            RigidAnchorObservation(anchorId: "w\(idx)", position: invRot(p))
        }
        submapAnchors.append(RigidAnchorObservation(anchorId: "w3", position: SIMD3(9.0, 0, 9.0), epochStatus: .moved))

        let tier1 = SubmapRegistrationEngine.attemptTier1AutoAlignment(
            submapId: "sub-2", submapAnchors: submapAnchors, worldAnchors: worldAnchors)
        XCTAssertEqual(tier1.outcome, .tier1AutoStaticAligned)
        XCTAssertEqual(tier1.transformWorldFromSubmap.tx, gt.tx, accuracy: 1e-4)
        XCTAssertEqual(tier1.transformWorldFromSubmap.yawRadians, gt.yawRadians, accuracy: 1e-4)

        // When all anchors were moved, Tier 1 MUST refuse to force merge and safely fall back to Tier 3 Independent Submap!
        let movedOnly = submapAnchors.map {
            RigidAnchorObservation(anchorId: $0.anchorId, position: $0.position, epochStatus: .moved)
        }
        let tier3 = SubmapRegistrationEngine.attemptTier1AutoAlignment(
            submapId: "sub-3", submapAnchors: movedOnly, worldAnchors: worldAnchors)
        XCTAssertEqual(tier3.outcome, .tier3IndependentSubmap)

        // Tier 2 manual 2-point correspondence recovers exact 4-DoF transform
        let tier2 = SubmapRegistrationEngine.applyTier2ManualPointAlignment(
            submapId: "sub-3",
            pickedSubmapPoints: [invRot(worldPts[0]), invRot(worldPts[2])],
            pickedWorldPoints: [worldPts[0], worldPts[2]]
        )
        XCTAssertEqual(tier2.outcome, .tier2HumanAssistedAligned)
        XCTAssertLessThan(tier2.inlierRMSE, 1e-4)
    }

    func testS2ProbabilisticLayoutCollisionDoorSwingAndCorridorLTurn() {
        let room = RoomShellRecord(widthMeters: 3.0, depthMeters: 4.0, heightMeters: 2.6, wallStdMeters: 0.01)

        // Shoe cabinet near wall + coffee table placed right inside cabinet's open door swing sweep (+Z)
        let cabinet = RoomObjectInstance(
            id: "cab", assetId: "a1", name: "鞋柜",
            xMeters: 0.0, zMeters: -1.60,
            widthMeters: 1.0, heightMeters: 1.0, depthMeters: 0.40,
            widthStdMeters: 0.01, heightStdMeters: 0.01, depthStdMeters: 0.01,
            swingClearanceMeters: 0.45, swingOpenEnabled: true
        )
        let benchInSwing = RoomObjectInstance(
            id: "bench", assetId: "a2", name: "换鞋凳",
            xMeters: 0.0, zMeters: -1.05,  // Solid bodies have 15cm gap, but inside cabinet's 45cm door swing!
            widthMeters: 0.80, heightMeters: 0.45, depthMeters: 0.35,
            widthStdMeters: 0.01, heightStdMeters: 0.01, depthStdMeters: 0.01
        )
        let reports = LayoutCollisionEngine.evaluateRoomLayout(room: room, instances: [cabinet, benchInSwing])
        // Inner bounds don't collide, but Outer bound + door swing sweep overlaps -> marginalNeedsRemeasure!
        XCTAssertEqual(reports["cab"]?.status, .marginalNeedsRemeasure)

        // Moving bench 60cm further back clears swing sweep -> pass!
        var benchClear = benchInSwing
        benchClear.zMeters = -0.35
        let clearReports = LayoutCollisionEngine.evaluateRoomLayout(room: room, instances: [cabinet, benchClear])
        XCTAssertEqual(clearReports["cab"]?.status, .pass)
        XCTAssertEqual(clearReports["bench"]?.status, .pass)

        // Corridor L-Turn Moving Path Check:
        // Two 1.0m corridors -> exact L_max for width 0.50m is ~1.83m.
        // 1.50m x 0.50m cabinet passes easily; 2.20m x 0.50m sofa definitely fails!
        let passTurn = LayoutCollisionEngine.evaluateCorridorLTurn(
            objectLengthMeters: 1.50, objectLengthStdMeters: 0.008,
            objectWidthMeters: 0.50, objectWidthStdMeters: 0.008,
            corridor1Meters: 1.00, corridor2Meters: 1.00, corridorStdMeters: 0.01
        )
        XCTAssertEqual(passTurn.status, .pass)

        let failTurn = LayoutCollisionEngine.evaluateCorridorLTurn(
            objectLengthMeters: 2.20, objectLengthStdMeters: 0.008,
            objectWidthMeters: 0.50, objectWidthStdMeters: 0.008,
            corridor1Meters: 1.00, corridor2Meters: 1.00, corridorStdMeters: 0.01
        )
        XCTAssertEqual(failTurn.status, .fail)

        let unknownTurn = LayoutCollisionEngine.evaluateCorridorLTurn(
            objectLengthMeters: 1.50, objectLengthStdMeters: 0.008,
            objectWidthMeters: 0.50, objectWidthStdMeters: 0.008,
            corridor1Meters: 1.00, corridor2Meters: 1.00, hasUnboundedUnknownFace: true
        )
        XCTAssertEqual(unknownTurn.status, .blockedByUnknown)
    }

    func testS2ActiveExperimentPlannerOBJExporterAndLOD1Overlay() throws {
        // 1. ActiveExperimentPlanner prioritizes unblocking unknown faces first, then ruler/baseline refinement
        let engine = GeometryEngineBridge()
        engine.initializeActivePrimitive(centerWorld: SIMD3(0, 0, -1.2), yawRadians: 0, extentsMeters: SIMD3(0.60, 0.80, 0.40))
        let snapUnknown = engine.setFaceHypothesis(face: .backNegZ, hypothesis: .unboundedUnknown)
        let recsBlocked = ActiveExperimentPlanner.recommend(
            primitive: snapUnknown, fittedShape: nil, fitDecision: .blockedByUnknown)
        XCTAssertEqual(recsBlocked.first?.kind, .confirmWallFlushOrBackFace)

        let snapFlush = engine.setFaceHypothesis(face: .backNegZ, hypothesis: .flatDefault)
        let recsLowBaseline = ActiveExperimentPlanner.recommend(
            primitive: snapFlush, fittedShape: nil, fitDecision: .marginalNeedsRemeasure)
        XCTAssertEqual(recsLowBaseline.first?.kind, .applyRulerOrCardScale)

        // 2. RoomGeometryExporter produces valid Wavefront OBJ (vertices + faces) and JSON report
        let asset = PersonalObjectAsset(
            name: "玄关鞋柜", rigidity: .articulated, primitive: snapFlush)
        let assetOBJ = RoomGeometryExporter.exportAssetOBJ(asset: asset, shapeKind: .box, depthObserved: true)
        XCTAssertTrue(assetOBJ.contains("v "))
        XCTAssertTrue(assetOBJ.contains("f "))

        let room = RoomShellRecord(widthMeters: 3.5, depthMeters: 4.2, heightMeters: 2.6)
        let inst = RoomObjectInstance.from(asset: asset, roomId: room.id, x: 0.2, z: -1.5)
        let roomOBJ = RoomGeometryExporter.exportRoomOBJ(room: room, instances: [inst])
        XCTAssertTrue(roomOBJ.contains("RoomFloor_"))
        XCTAssertTrue(roomOBJ.contains("Item_1_"))

        let jsonReport = try RoomGeometryExporter.exportJSONReport(title: "TestReport", instances: [inst])
        let decoded = try JSONDecoder().decode(ExportedReportSummary.self, from: jsonReport)
        XCTAssertEqual(decoded.objectCount, 1)
        XCTAssertEqual(decoded.items.first?.name, "玄关鞋柜")

        // 3. LOD 1 room context overlay emits dashed skeleton segments for same-room objects and culls LOD 2
        let farInst = RoomObjectInstance(
            id: "far", assetId: "a", name: "远房床", roomId: "other",
            widthMeters: 2.0, heightMeters: 0.5, depthMeters: 2.0, focusLOD: .lod2Background)
        let geom = PrimitiveOverlayGeometryBuilder.build(
            primitive: nil,
            roomContextInstances: [inst, farInst],
            arSessionFromRoomTransform: Transform4DoF(tx: 0.5, ty: 0, tz: -0.2, yawRadians: 0.25)
        )
        XCTAssertGreaterThan(geom.lineVertices.count, 40)
        // Verify Transform4DoF inverse round-trip
        let tf = Transform4DoF(tx: 1.3, ty: -0.4, tz: 2.1, yawRadians: 0.72)
        let pt = SIMD3<Double>(0.8, 0.5, -1.7)
        let back = tf.inverted().apply(to: tf.apply(to: pt))
        XCTAssertEqual(simd_distance(pt, back), 0.0, accuracy: 1e-9)
    }

    func testSpecialOpticalSurfaceMirrorGlassDepthFilterAndAnchorExclusion() {
        // 1. Mirror / Glass Window point filter rejects phantom behind-mirror / outdoor depth returns!
        var mirrorPoints: [SIMD3<Double>] = []
        // True mirror frame plane at z = -1.50m (camera at z = 0)
        for ix in 0..<6 {
            for iy in 0..<4 {
                mirrorPoints.append(SIMD3(-0.3 + Double(ix) * 0.12, -0.6 + Double(iy) * 0.4, -1.50))
            }
        }
        // Phantom reflection returns 0.8m–1.4m behind the mirror (z = -2.3m .. -2.9m)
        for k in 0..<8 {
            mirrorPoints.append(SIMD3(0.0, -0.2 + Double(k) * 0.08, -2.30 - Double(k) * 0.07))
        }

        let filtered = OpticalSurfacePointFilter.filterPoints(
            mirrorPoints,
            seedWorldPos: SIMD3(0, 0, -1.50),
            seedNormalWorld: SIMD3(0, 0, 1),
            opticalKind: .mirror,
            cameraWorldPos: SIMD3(0, 0, 0)
        )
        XCTAssertEqual(filtered.count, 24)
        XCTAssertTrue(filtered.allSatisfy { abs($0.z - (-1.50)) < 0.06 })

        // 2. Mirrors and Glass Windows are strictly excluded from rigid relocalization anchors even when `.static`!
        let wall = RoomObjectInstance(
            id: "wall-cab", assetId: "a1", name: "书柜", roomId: "r1", rigidity: .static, surfaceOpticalKind: .standard,
            widthMeters: 1.0, heightMeters: 2.0, depthMeters: 0.35)
        let mirror = RoomObjectInstance(
            id: "mirror", assetId: "a2", name: "穿衣镜", roomId: "r1", rigidity: .static, surfaceOpticalKind: .mirror,
            widthMeters: 0.6, heightMeters: 1.7, depthMeters: 0.03)
        let window = RoomObjectInstance(
            id: "win", assetId: "a3", name: "落地窗", roomId: "r1", rigidity: .static, surfaceOpticalKind: .glassWindow,
            widthMeters: 2.2, heightMeters: 2.4, depthMeters: 0.05)

        let anchors = RoomLODManager.rigidLocalizationAnchors(from: [wall, mirror, window], inRoomId: "r1")
        XCTAssertEqual(anchors.map(\.id), ["wall-cab"])

        // 3. Mirror planar overlay emits extra specular reflection diagonal strokes
        let engine = GeometryEngineBridge()
        let fit = engine.fitMultiShape(
            worldPoints: filtered,
            seedWorldPos: SIMD3(0, 0, -1.50),
            seedNormalWorld: SIMD3(0, 0, 1),
            requestedKind: .planar,
            cameraWorldPos: SIMD3(0, 0, 0)
        )
        let stdGeom = PrimitiveOverlayGeometryBuilder.build(
            primitive: fit.boxState, fittedShape: fit, showUncertaintyShell: false, surfaceOpticalKind: .standard)
        let mirrorGeom = PrimitiveOverlayGeometryBuilder.build(
            primitive: fit.boxState, fittedShape: fit, showUncertaintyShell: false, surfaceOpticalKind: .mirror)
        XCTAssertGreaterThan(mirrorGeom.overlayUnoccludedLineVertices.count, stdGeom.overlayUnoccludedLineVertices.count)

        // 4. Full-Room Shell Wireframe & Independent AR Placement Ghost render even when active `primitive` is nil!
        let shell = RoomShellOverlayPreview(
            centerXZ: SIMD2<Float>(0, -1.5), floorY: 0, widthMeters: 3.6, depthMeters: 4.4, heightMeters: 2.6,
            openingPositionsWorld: [SIMD3<Float>(0, 1.0, -3.7)])
        let ghost = ARPlacementGhostState(
            baseCenterWorld: SIMD3<Float>(0.2, 0, -1.4),
            widthMeters: 1.2, heightMeters: 1.05, depthMeters: 0.38,
            yawRadians: 0.35, isAnchored: true, collisionStatus: .pass,
            swingClearanceMeters: 0.42, showSwingArc: true, slotWidthMeters: 1.30)
        let roomAndPlacementGeom = PrimitiveOverlayGeometryBuilder.build(
            primitive: nil,
            roomShellPreview: shell,
            arPlacementGhost: ghost
        )
        XCTAssertGreaterThan(roomAndPlacementGeom.overlayUnoccludedLineVertices.count, 80)
        XCTAssertEqual(roomAndPlacementGeom.pointVertices.count, 1)  // Opening beacon point
    }
}
