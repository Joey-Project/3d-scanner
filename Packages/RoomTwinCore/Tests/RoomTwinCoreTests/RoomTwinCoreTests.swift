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
        // Applying a correlated derived tool sharing the same provenance root must NEVER tighten uncertainty
        // beyond the master reference (and relaxes if the replacement calibration is less precise).
        XCTAssertGreaterThanOrEqual(s2.widthStdMeters, s1.widthStdMeters - 1e-9)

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

        // Repeated refinement with the exact same 1.04 scale observation must be idempotent (must NOT compound!).
        let report2 = engine.refineFactorGraphFP64(faceObservations: [], lengthObservations: [], scaleObservations: scaleObs)
        let report3 = engine.refineFactorGraphFP64(faceObservations: [], lengthObservations: [], scaleObservations: scaleObs)
        XCTAssertEqual(report2.widthMeters, report.widthMeters, accuracy: 0.004)
        XCTAssertEqual(report3.widthMeters, report.widthMeters, accuracy: 0.004)
        XCTAssertEqual(report3.estimatedScale, 1.04, accuracy: 0.008)

        // Repeated refinement with a noisy (2%) scale observation must anchor the LiDAR baseline prior to 1.0
        // rather than recentering it each call (strictly idempotent widths without new evidence).
        let noisyEngine = GeometryEngineBridge()
        noisyEngine.initializeActivePrimitive(
            centerWorld: SIMD3(0, 0, -1.2), yawRadians: 0, extentsMeters: SIMD3(0.60, 0.80, 0.40))
        let noisyScale = [FactorGraphScaleInput(measuredScale: 1.04, relativeStdDev: 0.02, provenanceRootHash: 777)]
        let rA = noisyEngine.refineFactorGraphFP64(faceObservations: [], lengthObservations: [], scaleObservations: noisyScale)
        let rB = noisyEngine.refineFactorGraphFP64(faceObservations: [], lengthObservations: [], scaleObservations: noisyScale)
        let rC = noisyEngine.refineFactorGraphFP64(faceObservations: [], lengthObservations: [], scaleObservations: noisyScale)
        XCTAssertEqual(rB.widthMeters, rA.widthMeters, accuracy: 1e-6)
        XCTAssertEqual(rC.widthMeters, rA.widthMeters, accuracy: 1e-6)
    }

    func testS1RefitPreservesManualConstraintsAndPlanarFlatnessUsesFittedPlane() {
        let engine = GeometryEngineBridge()
        let cam = SIMD3<Double>(0.0, 0.0, 0.6)
        var planePts: [SIMD3<Double>] = []
        for ix in 0..<10 {
            for iy in 0..<10 {
                let x = -0.30 + (Double(ix) / 9.0) * 0.60
                let y = -0.50 + (Double(iy) / 9.0) * 1.00
                planePts.append(SIMD3(x, y, -1.20))
            }
        }
        let fit1 = engine.fitMultiShape(
            worldPoints: planePts,
            seedWorldPos: SIMD3(0, 0, -1.20),
            seedNormalWorld: SIMD3(0, 0, 1),
            requestedKind: .auto,
            cameraWorldPos: cam
        )
        XCTAssertEqual(fit1.detectedKind, .planar)

        // 1. Planar flatness on perfectly coplanar points must report ~0mm RMS & no bump (NOT 30mm bounding offset!).
        let flat = engine.evaluateFaceFlatness(face: .frontPosZ, worldPoints: planePts)
        XCTAssertEqual(flat.sampleCount, 100)
        XCTAssertLessThan(flat.rmsMeters, 0.002)
        XCTAssertFalse(flat.hasSignificantBump)

        // 2. Manual dimension override (0.75m ± 10mm width) must survive subsequent refits with authoritative std preserved!
        _ = engine.applyManualDimension(axis: 0, measuredMeters: 0.75, instrumentStdMeters: 0.010)
        let fit2 = engine.fitMultiShape(
            worldPoints: planePts,
            seedWorldPos: SIMD3(0, 0, -1.20),
            seedNormalWorld: SIMD3(0, 0, 1),
            requestedKind: .auto,
            cameraWorldPos: cam
        )
        XCTAssertEqual(fit2.widthMeters, 0.75, accuracy: 0.003)
        XCTAssertEqual(fit2.planeWidthMeters, 0.75, accuracy: 0.003)
        XCTAssertEqual(fit2.boxState.widthMeters, 0.75, accuracy: 0.003)
        XCTAssertEqual(fit2.widthStdMeters, fit2.boxState.widthStdMeters, accuracy: 1e-6)
        XCTAssertEqual(fit2.widthStdMeters, 0.010, accuracy: 0.0005)

        // 3. Entering an authoritative manual depth on a planar fit clears the UnboundedUnknown block!
        XCTAssertTrue(fit2.hasUnboundedUnknownFace)
        let afterDepth = engine.applyManualDimension(axis: 2, measuredMeters: 0.25, instrumentStdMeters: 0.001)
        XCTAssertEqual(afterDepth.depthMeters, 0.25, accuracy: 1e-4)
        XCTAssertFalse(afterDepth.hasUnboundedUnknownFace)

        // 4. Repeated applyScaleCalibration with the same absolute scale factor is strictly idempotent!
        let s1 = engine.applyScaleCalibration(scaleFactor: 1.04, relativeScaleStd: 0.003, provenanceRootHash: 77)
        let s2 = engine.applyScaleCalibration(scaleFactor: 1.04, relativeScaleStd: 0.003, provenanceRootHash: 77)
        let s3 = engine.applyScaleCalibration(scaleFactor: 1.04, relativeScaleStd: 0.003, provenanceRootHash: 77)
        XCTAssertEqual(s2.widthMeters, s1.widthMeters, accuracy: 1e-4)
        XCTAssertEqual(s3.widthMeters, s1.widthMeters, accuracy: 1e-4)

        // 5. Horizontal tabletop planar scan (1.0m x 0.6m) preserves horizontal world extents (W=1.0, H=0.02, D=0.6)
        //    and persists full planar basis inside PersonalObjectAsset!
        let tableEngine = GeometryEngineBridge()
        var tablePts: [SIMD3<Double>] = []
        for ix in 0..<10 {
            for iz in 0..<10 {
                let x = -0.50 + (Double(ix) / 9.0) * 1.00
                let z = -1.50 + (Double(iz) / 9.0) * 0.60
                tablePts.append(SIMD3(x, 0.75, z))
            }
        }
        let tableFit = tableEngine.fitMultiShape(
            worldPoints: tablePts,
            seedWorldPos: SIMD3(0, 0.75, -1.20),
            seedNormalWorld: SIMD3(0, 1, 0),
            requestedKind: .planar,
            cameraWorldPos: SIMD3(0, 1.5, -0.5)
        )
        XCTAssertEqual(tableFit.detectedKind, .planar)
        XCTAssertGreaterThan(abs(tableFit.planeNormalY), 0.9)
        XCTAssertEqual(tableFit.boxState.heightMeters, 0.02, accuracy: 0.005)
        let horizDims = [tableFit.boxState.widthMeters, tableFit.boxState.depthMeters].sorted()
        XCTAssertEqual(horizDims[0], 0.60, accuracy: 0.03)
        XCTAssertEqual(horizDims[1], 1.00, accuracy: 0.03)
        XCTAssertEqual(tableFit.yawRadians, tableFit.boxState.yawRadians, accuracy: 1e-6)

        // 6. Camera movement alone without real surface points on opposite faces must NEVER fabricate Observed confidence!
        let partialEngine = GeometryEngineBridge()
        var partialPts: [SIMD3<Double>] = []
        for iu in 0..<8 {
            for iv in 0..<8 {
                let u = Double(iu) / 7.0
                let v = Double(iv) / 7.0
                // Front (+Z) face only
                partialPts.append(SIMD3(-0.30 + u * 0.60, -0.40 + v * 0.80, -1.00))
                // Right (+X) face only
                partialPts.append(SIMD3(0.30, -0.40 + v * 0.80, -1.40 + u * 0.40))
            }
        }
        let fitFrontRight = partialEngine.fitMultiShape(
            worldPoints: partialPts,
            seedWorldPos: SIMD3(0, 0, -1.2),
            seedNormalWorld: SIMD3(0, 0, 1),
            requestedKind: .box,
            cameraWorldPos: SIMD3(1.0, 0.1, 0.2)
        )
        let fitMovedCam = partialEngine.fitMultiShape(
            worldPoints: partialPts,
            seedWorldPos: SIMD3(0, 0, -1.2),
            seedNormalWorld: SIMD3(0, 0, 1),
            requestedKind: .box,
            cameraWorldPos: SIMD3(-1.2, 0.1, -2.6)
        )
        // Left (-X) and Back (-Z) have zero real surface points, so width uncertainty must remain high (~35mm), not ~3.5mm!
        XCTAssertGreaterThan(fitMovedCam.widthStdMeters, 0.025)
        XCTAssertGreaterThanOrEqual(fitMovedCam.widthStdMeters, fitFrontRight.widthStdMeters - 0.005)

        // 7. Trimming a planar face (-10mm on Right) must propagate to BOTH boxState and planar shape after refit!
        let trimPlaneEngine = GeometryEngineBridge()
        _ = trimPlaneEngine.fitMultiShape(
            worldPoints: planePts,
            seedWorldPos: SIMD3(0, 0, -1.20),
            seedNormalWorld: SIMD3(0, 0, 1),
            requestedKind: .planar,
            cameraWorldPos: cam
        )
        _ = trimPlaneEngine.trimFace(.rightPosX, deltaMeters: -0.010)
        let afterTrimRefit = trimPlaneEngine.fitMultiShape(
            worldPoints: planePts,
            seedWorldPos: SIMD3(0, 0, -1.20),
            seedNormalWorld: SIMD3(0, 0, 1),
            requestedKind: .planar,
            cameraWorldPos: cam
        )
        XCTAssertEqual(afterTrimRefit.planeWidthMeters, afterTrimRefit.boxState.widthMeters, accuracy: 1e-6)
        XCTAssertEqual(afterTrimRefit.planeWidthMeters, 0.590, accuracy: 0.003)
        XCTAssertEqual(afterTrimRefit.centerX, afterTrimRefit.boxState.centerX, accuracy: 1e-6)
        XCTAssertEqual(afterTrimRefit.centerX, -0.005, accuracy: 0.003)

        // Orbiting behind the vertical plane must preserve plane normal & face identities (center stays -5mm, NOT +5mm!).
        let afterOppositeCamRefit = trimPlaneEngine.fitMultiShape(
            worldPoints: planePts,
            seedWorldPos: SIMD3(0, 0, -1.20),
            seedNormalWorld: SIMD3(0, 0, 1),
            requestedKind: .planar,
            cameraWorldPos: SIMD3(0, 0, -2.5)
        )
        XCTAssertEqual(afterOppositeCamRefit.planeWidthMeters, 0.590, accuracy: 0.003)
        XCTAssertEqual(afterOppositeCamRefit.centerX, -0.005, accuracy: 0.003)

        // 8. Authoritative manual measurement (750 ± 1mm) must remain strictly untouched during repeated FP64 scale refinement!
        let manualScaleEngine = GeometryEngineBridge()
        manualScaleEngine.initializeActivePrimitive(
            centerWorld: SIMD3(0, 0, -1.2), yawRadians: 0, extentsMeters: SIMD3(0.60, 0.80, 0.40))
        _ = manualScaleEngine.applyManualDimension(axis: 0, measuredMeters: 0.750, instrumentStdMeters: 0.001)
        let tightScale = [FactorGraphScaleInput(measuredScale: 1.04, relativeStdDev: 0.001, provenanceRootHash: 888)]
        let mr1 = manualScaleEngine.refineFactorGraphFP64(faceObservations: [], lengthObservations: [], scaleObservations: tightScale)
        let mr2 = manualScaleEngine.refineFactorGraphFP64(faceObservations: [], lengthObservations: [], scaleObservations: tightScale)
        XCTAssertEqual(mr1.widthMeters, 0.750, accuracy: 1e-6)
        XCTAssertEqual(mr1.widthStdMeters, 0.001, accuracy: 1e-5)
        XCTAssertEqual(mr2.widthMeters, 0.750, accuracy: 1e-6)
        XCTAssertEqual(mr2.widthStdMeters, 0.001, accuracy: 1e-5)

        // 9. Accepted thin manual dimension (15 mm) must NOT be enlarged to 20 mm in snapshots!
        let thinSnap = manualScaleEngine.applyManualDimension(axis: 2, measuredMeters: 0.015, instrumentStdMeters: 0.001)
        XCTAssertEqual(thinSnap.depthMeters, 0.015, accuracy: 1e-5)

        // 10. A 1.0m x 0.6m plane tilted 30° from horizontal must preserve intrinsic 0.60m planeHeightMeters (not 0.5196m projection)!
        let tiltEngine = GeometryEngineBridge()
        let tiltRad = 30.0 * Double.pi / 180.0
        var tiltPts: [SIMD3<Double>] = []
        for ix in 0..<10 {
            for iv in 0..<10 {
                let u = -0.50 + (Double(ix) / 9.0) * 1.00
                let v = -0.30 + (Double(iv) / 9.0) * 0.60
                let y = 0.80 + v * sin(tiltRad)
                let z = -1.20 + v * cos(tiltRad)
                tiltPts.append(SIMD3(u, y, z))
            }
        }
        let tiltFit = tiltEngine.fitMultiShape(
            worldPoints: tiltPts,
            seedWorldPos: SIMD3(0, 0.80, -1.20),
            seedNormalWorld: SIMD3(0, cos(tiltRad), -sin(tiltRad)),
            requestedKind: .planar,
            cameraWorldPos: SIMD3(0, 1.5, -0.3)
        )
        XCTAssertEqual(tiltFit.detectedKind, .planar)
        let intrinsicDims = [tiltFit.planeWidthMeters, tiltFit.planeHeightMeters].sorted()
        XCTAssertEqual(intrinsicDims[0], 0.60, accuracy: 0.015)
        XCTAssertEqual(intrinsicDims[1], 1.00, accuracy: 0.015)

        // Entering 500mm projected depth on the 30°-tilted plane must preserve intrinsic ~577.35mm after refit!
        _ = tiltEngine.applyManualDimension(axis: 2, measuredMeters: 0.500, instrumentStdMeters: 0.001)
        let tiltAfterManualRefit = tiltEngine.fitMultiShape(
            worldPoints: tiltPts,
            seedWorldPos: SIMD3(0, 0.80, -1.20),
            seedNormalWorld: SIMD3(0, cos(tiltRad), -sin(tiltRad)),
            requestedKind: .planar,
            cameraWorldPos: SIMD3(0, 1.5, -0.3)
        )
        XCTAssertEqual(tiltAfterManualRefit.planeHeightMeters, 0.500 / cos(tiltRad), accuracy: 0.010)

        // 11. Isotropic 600mm square-footprint box must preserve established yaw when camera moves 45°!
        let sqEngine = GeometryEngineBridge()
        var sqPts: [SIMD3<Double>] = []
        for i in 0..<8 {
            for j in 0..<8 {
                let u = -0.30 + (Double(i) / 7.0) * 0.60
                let y = -0.30 + (Double(j) / 7.0) * 0.60
                sqPts.append(SIMD3(u, y, -0.90))
                sqPts.append(SIMD3(u, y, -1.50))
                sqPts.append(SIMD3(-0.30, y, -1.50 + (Double(i) / 7.0) * 0.60))
                sqPts.append(SIMD3(0.30, y, -1.50 + (Double(i) / 7.0) * 0.60))
            }
        }
        _ = sqEngine.fitMultiShape(
            worldPoints: sqPts,
            seedWorldPos: SIMD3(0, 0, -1.20),
            seedNormalWorld: SIMD3(0, 0, 1),
            requestedKind: .box,
            cameraWorldPos: SIMD3(0, 0, 0.2)
        )
        _ = sqEngine.trimFace(.rightPosX, deltaMeters: -0.010)
        let sqRefit45 = sqEngine.fitMultiShape(
            worldPoints: sqPts,
            seedWorldPos: SIMD3(0, 0, -1.20),
            seedNormalWorld: SIMD3(0, 0, 1),
            requestedKind: .box,
            cameraWorldPos: SIMD3(1.2, 0, 0.0)
        )
        XCTAssertEqual(sqRefit45.widthMeters, 0.590, accuracy: 0.010)
        XCTAssertEqual(sqRefit45.depthMeters, 0.600, accuracy: 0.010)

        // 12. Repeated empty-observation FP64 solves must keep BOTH width AND std strictly idempotent (no recursive inflation)!
        let repEngine = GeometryEngineBridge()
        repEngine.initializeActivePrimitive(
            centerWorld: SIMD3(0, 0, -1.2), yawRadians: 0, extentsMeters: SIMD3(0.60, 0.80, 0.40))
        let repScale = [FactorGraphScaleInput(measuredScale: 1.04, relativeStdDev: 0.02, provenanceRootHash: 901)]
        let rep1 = repEngine.refineFactorGraphFP64(faceObservations: [], lengthObservations: [], scaleObservations: repScale)
        var repLast = rep1
        for _ in 0..<5 {
            repLast = repEngine.refineFactorGraphFP64(faceObservations: [], lengthObservations: [], scaleObservations: repScale)
        }
        XCTAssertEqual(repLast.widthMeters, rep1.widthMeters, accuracy: 1e-6)
        XCTAssertEqual(repLast.widthStdMeters, rep1.widthStdMeters, accuracy: 1e-6)

        // 13. Side-profile flatness after 1.04x ruler calibration must evaluate samples in the calibrated frame (0mm RMS)!
        _ = sqEngine.applyScaleCalibration(scaleFactor: 1.04, relativeScaleStd: 0.002, provenanceRootHash: 902)
        let flatCal = sqEngine.evaluateFaceFlatness(face: .frontPosZ, worldPoints: sqPts)
        XCTAssertGreaterThan(flatCal.sampleCount, 10)
        XCTAssertLessThan(flatCal.rmsMeters, 0.002)
        XCTAssertFalse(flatCal.hasSignificantBump)

        // 14. Single-plane points requested as Box or Freeform must NOT fabricate observed depth (rawDepthSpan == 0)!
        for reqKind in [FittedShapeKind.box, FittedShapeKind.freeform] {
            let singleEng = GeometryEngineBridge()
            let singleFit = singleEng.fitMultiShape(
                worldPoints: planePts,
                seedWorldPos: SIMD3(0, 0, -1.20),
                seedNormalWorld: SIMD3(0, 0, 1),
                requestedKind: reqKind,
                cameraWorldPos: cam
            )
            XCTAssertFalse(singleFit.depthObserved)
            XCTAssertTrue(singleFit.hasUnboundedUnknownFace)
        }

        // 15. User-authored face hypothesis (+30mm protrusion) must survive ingestDepthPoints() snap!
        let hypEngine = GeometryEngineBridge()
        var boxFullPts: [SIMD3<Double>] = []
        for ix in 0..<6 {
            for iy in 0..<6 {
                let x = -0.30 + Double(ix) * 0.12
                let y = -0.40 + Double(iy) * 0.16
                boxFullPts.append(SIMD3(x, y, -1.00))
                boxFullPts.append(SIMD3(x, y, -1.40))
            }
        }
        _ = hypEngine.fitMultiShape(
            worldPoints: boxFullPts,
            seedWorldPos: SIMD3(0, 0, -1.2),
            seedNormalWorld: SIMD3(0, 0, 1),
            requestedKind: .box,
            cameraWorldPos: SIMD3(0, 0, 0.5)
        )
        _ = hypEngine.setFaceHypothesis(face: .frontPosZ, hypothesis: .protruding, offsetMeters: 0.030)
        let afterSnap = hypEngine.ingestDepthPoints(boxFullPts, cameraWorldPos: SIMD3(0, 0, 0.5), depthNoiseMeters: 0.014)
        XCTAssertEqual(afterSnap.depthMeters, 0.430, accuracy: 0.005)

        // 16. Relative scale std (0.5% at scale 1.20) must convert to absolute std (1.20 * 0.005 = 0.006)!
        let relScaleEngine = GeometryEngineBridge()
        relScaleEngine.initializeActivePrimitive(
            centerWorld: SIMD3(0, 0, -1.2), yawRadians: 0, extentsMeters: SIMD3(0.60, 0.80, 0.40))
        let relRep = relScaleEngine.refineFactorGraphFP64(
            faceObservations: [],
            lengthObservations: [],
            scaleObservations: [FactorGraphScaleInput(measuredScale: 1.20, relativeStdDev: 0.005, provenanceRootHash: 999)]
        )
        // Analytic posterior of N(1.0, 0.015^2) and N(1.20, 0.006^2): mean = 1.172414, std = 0.005571
        XCTAssertEqual(relRep.estimatedScale, 1.172414, accuracy: 0.001)
        XCTAssertEqual(relRep.scaleStdDev, 0.005571, accuracy: 0.0002)

        // 17. Calibrated ingestDepthPoints snap must preserve scaled dimensions (624 x 832 x 416mm at 1.04x)!
        let snapCalEng = GeometryEngineBridge()
        var full6Pts: [SIMD3<Double>] = []
        for i in 0..<6 {
            for j in 0..<6 {
                let u = -0.30 + (Double(i) / 5.0) * 0.60
                let v = -0.40 + (Double(j) / 5.0) * 0.80
                let w = -0.20 + (Double(i) / 5.0) * 0.40
                full6Pts.append(SIMD3(u, v, -1.00))
                full6Pts.append(SIMD3(u, v, -1.40))
                full6Pts.append(SIMD3(0.30, v, -1.20 + w))
                full6Pts.append(SIMD3(-0.30, v, -1.20 + w))
                full6Pts.append(SIMD3(u, 0.40, -1.20 + (-0.20 + (Double(j) / 5.0) * 0.40)))
                full6Pts.append(SIMD3(u, -0.40, -1.20 + (-0.20 + (Double(j) / 5.0) * 0.40)))
            }
        }
        _ = snapCalEng.fitMultiShape(
            worldPoints: full6Pts,
            seedWorldPos: SIMD3(0, 0, -1.2),
            seedNormalWorld: SIMD3(0, 0, 1),
            requestedKind: .box,
            cameraWorldPos: SIMD3(0.8, 0.3, 0.4)
        )
        let scaledBox = snapCalEng.applyScaleCalibration(scaleFactor: 1.04, relativeScaleStd: 0.04, provenanceRootHash: 912)
        let snappedCal = snapCalEng.ingestDepthPoints(full6Pts, cameraWorldPos: SIMD3(0.8, 0.3, 0.4), depthNoiseMeters: 0.014)
        XCTAssertEqual(snappedCal.widthMeters, scaledBox.widthMeters, accuracy: 0.004)
        XCTAssertEqual(snappedCal.heightMeters, scaledBox.heightMeters, accuracy: 0.004)
        XCTAssertEqual(snappedCal.depthMeters, scaledBox.depthMeters, accuracy: 0.004)

        // 18. Retained face trim on a previously Inferred face must survive ingestDepthPoints() snap from that side!
        let trimSnapEng = GeometryEngineBridge()
        _ = trimSnapEng.fitMultiShape(
            worldPoints: full6Pts,
            seedWorldPos: SIMD3(0, 0, -1.2),
            seedNormalWorld: SIMD3(0, 0, 1),
            requestedKind: .box,
            cameraWorldPos: SIMD3(0.8, 0.0, 0.2)
        )
        _ = trimSnapEng.trimFace(.leftNegX, deltaMeters: -0.010)
        let afterLeftSnap = trimSnapEng.ingestDepthPoints(
            full6Pts, cameraWorldPos: SIMD3(-1.0, 0.0, -1.2), depthNoiseMeters: 0.014)
        XCTAssertEqual(afterLeftSnap.widthMeters, 0.590, accuracy: 0.004)

        // 19. Scale calibration after a physical face trim (-50mm) must match subsequent refit (600*1.20 - 50 = 670mm)!
        let trimCalEng = GeometryEngineBridge()
        _ = trimCalEng.fitMultiShape(
            worldPoints: planePts,
            seedWorldPos: SIMD3(0, 0, -1.20),
            seedNormalWorld: SIMD3(0, 0, 1),
            requestedKind: .planar,
            cameraWorldPos: cam
        )
        _ = trimCalEng.trimFace(.rightPosX, deltaMeters: -0.050)
        let afterCal = trimCalEng.applyScaleCalibration(scaleFactor: 1.20, relativeScaleStd: 0.003, provenanceRootHash: 931)
        let afterCalRefit = trimCalEng.fitMultiShape(
            worldPoints: planePts,
            seedWorldPos: SIMD3(0, 0, -1.20),
            seedNormalWorld: SIMD3(0, 0, 1),
            requestedKind: .planar,
            cameraWorldPos: cam
        )
        XCTAssertEqual(afterCal.widthMeters, 0.670, accuracy: 0.004)
        XCTAssertEqual(afterCalRefit.widthMeters, afterCal.widthMeters, accuracy: 0.004)

        // 20. Explicit face hypothesis (+30mm protrusion) added AFTER manual 750mm dimension must survive refit (780mm)!
        let manHypEng = GeometryEngineBridge()
        _ = manHypEng.fitMultiShape(
            worldPoints: planePts,
            seedWorldPos: SIMD3(0, 0, -1.20),
            seedNormalWorld: SIMD3(0, 0, 1),
            requestedKind: .planar,
            cameraWorldPos: cam
        )
        _ = manHypEng.applyManualDimension(axis: 0, measuredMeters: 0.750, instrumentStdMeters: 0.001)
        let afterProtrude = manHypEng.setFaceHypothesis(face: .rightPosX, hypothesis: .protruding, offsetMeters: 0.030)
        XCTAssertEqual(afterProtrude.widthMeters, 0.780, accuracy: 0.001)
        let afterManHypRefit = manHypEng.fitMultiShape(
            worldPoints: planePts,
            seedWorldPos: SIMD3(0, 0, -1.20),
            seedNormalWorld: SIMD3(0, 0, 1),
            requestedKind: .planar,
            cameraWorldPos: cam
        )
        XCTAssertEqual(afterManHypRefit.boxState.widthMeters, 0.780, accuracy: 0.002)
        XCTAssertEqual(afterManHypRefit.planeWidthMeters, 0.780, accuracy: 0.002)

        // 21. FP64 scale refinement after a physical face trim (-50mm) must match subsequent fitMultiShape identically!
        let trimFP64Eng = GeometryEngineBridge()
        _ = trimFP64Eng.fitMultiShape(
            worldPoints: planePts,
            seedWorldPos: SIMD3(0, 0, -1.20),
            seedNormalWorld: SIMD3(0, 0, 1),
            requestedKind: .planar,
            cameraWorldPos: cam
        )
        _ = trimFP64Eng.trimFace(.rightPosX, deltaMeters: -0.050)
        let fp64TrimRep = trimFP64Eng.refineFactorGraphFP64(
            faceObservations: [],
            lengthObservations: [],
            scaleObservations: [FactorGraphScaleInput(measuredScale: 1.20, relativeStdDev: 0.003, provenanceRootHash: 941)]
        )
        let fp64TrimRefit = trimFP64Eng.fitMultiShape(
            worldPoints: planePts,
            seedWorldPos: SIMD3(0, 0, -1.20),
            seedNormalWorld: SIMD3(0, 0, 1),
            requestedKind: .planar,
            cameraWorldPos: cam
        )
        XCTAssertEqual(fp64TrimRefit.widthMeters, fp64TrimRep.widthMeters, accuracy: 0.001)

        // 22. Square 600x600mm horizontal tabletop must keep its trimmed edge on X even after asymmetric edge samples!
        let sqTableEng = GeometryEngineBridge()
        var sqTablePts: [SIMD3<Double>] = []
        for ix in 0..<8 {
            for iz in 0..<8 {
                let x = -0.30 + (Double(ix) / 7.0) * 0.60
                let z = -1.50 + (Double(iz) / 7.0) * 0.60
                sqTablePts.append(SIMD3(x, 0.75, z))
            }
        }
        let sqTableInit = sqTableEng.fitMultiShape(
            worldPoints: sqTablePts,
            seedWorldPos: SIMD3(0, 0.75, -1.20),
            seedNormalWorld: SIMD3(0, 1, 0),
            requestedKind: .planar,
            cameraWorldPos: SIMD3(0, 1.5, -0.4)
        )
        let afterSqTrim = sqTableEng.trimFace(.rightPosX, deltaMeters: -0.010)
        var perturbedSqPts = sqTablePts
        // Add 4 extra samples along the +/-Z edges so raw PCA would otherwise rotate 90°!
        perturbedSqPts.append(contentsOf: [
            SIMD3(0.0, 0.75, -0.90), SIMD3(0.05, 0.75, -0.90),
            SIMD3(0.0, 0.75, -1.50), SIMD3(-0.05, 0.75, -1.50),
        ])
        let sqTableRefit = sqTableEng.fitMultiShape(
            worldPoints: perturbedSqPts,
            seedWorldPos: SIMD3(0, 0.75, -1.20),
            seedNormalWorld: SIMD3(0, 1, 0),
            requestedKind: .planar,
            cameraWorldPos: SIMD3(0, 1.5, -0.4)
        )
        XCTAssertEqual(sqTableRefit.planeWidthMeters, 0.590, accuracy: 0.003)
        XCTAssertEqual(sqTableRefit.centerX, afterSqTrim.centerX, accuracy: 0.002)
        XCTAssertEqual(sqTableRefit.centerZ, afterSqTrim.centerZ, accuracy: 0.002)
        XCTAssertEqual(sqTableRefit.planeAxisUX, sqTableInit.planeAxisUX, accuracy: 0.05)

        // 23. Entering manual depth (120mm) on a single-surface Box fit must publish depthObserved == true & depthMeters == 0.120!
        let manualDepthBoxEng = GeometryEngineBridge()
        let beforeManualDepth = manualDepthBoxEng.fitMultiShape(
            worldPoints: planePts,
            seedWorldPos: SIMD3(0, 0, -1.20),
            seedNormalWorld: SIMD3(0, 0, 1),
            requestedKind: .box,
            cameraWorldPos: cam
        )
        XCTAssertFalse(beforeManualDepth.depthObserved)
        _ = manualDepthBoxEng.applyManualDimension(axis: 2, measuredMeters: 0.120, instrumentStdMeters: 0.001)
        let afterManualDepth = manualDepthBoxEng.fitMultiShape(
            worldPoints: planePts,
            seedWorldPos: SIMD3(0, 0, -1.20),
            seedNormalWorld: SIMD3(0, 0, 1),
            requestedKind: .box,
            cameraWorldPos: cam
        )
        XCTAssertTrue(afterManualDepth.depthObserved)
        XCTAssertEqual(afterManualDepth.depthMeters, 0.120, accuracy: 0.001)

        // 24. Trimming +Z face of a 30°-tilted plane (-50mm) must keep the shifted planar center ON the original plane (0mm off-plane drift)!
        let tiltTrimEng = GeometryEngineBridge()
        let tiltBase = tiltTrimEng.fitMultiShape(
            worldPoints: tiltPts,
            seedWorldPos: SIMD3(0, 0.80, -1.20),
            seedNormalWorld: SIMD3(0, cos(tiltRad), -sin(tiltRad)),
            requestedKind: .planar,
            cameraWorldPos: SIMD3(0, 1.5, -0.3)
        )
        _ = tiltTrimEng.trimFace(.frontPosZ, deltaMeters: -0.050)
        let tiltTrimRefit = tiltTrimEng.fitMultiShape(
            worldPoints: tiltPts,
            seedWorldPos: SIMD3(0, 0.80, -1.20),
            seedNormalWorld: SIMD3(0, cos(tiltRad), -sin(tiltRad)),
            requestedKind: .planar,
            cameraWorldPos: SIMD3(0, 1.5, -0.3)
        )
        let dc = SIMD3<Double>(
            tiltTrimRefit.centerX - tiltBase.centerX,
            tiltTrimRefit.centerY - tiltBase.centerY,
            tiltTrimRefit.centerZ - tiltBase.centerZ
        )
        let nBase = SIMD3<Double>(tiltBase.planeNormalX, tiltBase.planeNormalY, tiltBase.planeNormalZ)
        XCTAssertLessThan(abs(simd_dot(dc, nBase)), 0.001)

        // Flatness check on TopPosY of a 30°-tilted plane must evaluate against the fitted plane (0mm RMS, no false bump)!
        let tiltTopFlat = tiltTrimEng.evaluateFaceFlatness(face: .topPosY, worldPoints: tiltPts)
        XCTAssertGreaterThan(tiltTopFlat.sampleCount, 50)
        XCTAssertLessThan(tiltTopFlat.rmsMeters, 0.002)
        XCTAssertFalse(tiltTopFlat.hasSignificantBump)

        // 25. Horizontal tabletop requested as Box or Freeform must mark missing underside Unknown (not PASS via XZ span)!
        for reqKind in [FittedShapeKind.box, FittedShapeKind.freeform] {
            let horizSingleEng = GeometryEngineBridge()
            let horizFit = horizSingleEng.fitMultiShape(
                worldPoints: tablePts,
                seedWorldPos: SIMD3(0, 0.75, -1.20),
                seedNormalWorld: SIMD3(0, 1, 0),
                requestedKind: reqKind,
                cameraWorldPos: SIMD3(0, 1.5, -0.5)
            )
            XCTAssertTrue(horizFit.hasUnboundedUnknownFace)
            // Entering manual Y-thickness (120mm) on the horizontal tabletop must clear unknown & publish depthObserved == true!
            _ = horizSingleEng.applyManualDimension(axis: 1, measuredMeters: 0.120, instrumentStdMeters: 0.001)
            let horizAfterManualY = horizSingleEng.fitMultiShape(
                worldPoints: tablePts,
                seedWorldPos: SIMD3(0, 0.75, -1.20),
                seedNormalWorld: SIMD3(0, 1, 0),
                requestedKind: reqKind,
                cameraWorldPos: SIMD3(0, 1.5, -0.5)
            )
            XCTAssertFalse(horizAfterManualY.hasUnboundedUnknownFace)
            XCTAssertTrue(horizAfterManualY.depthObserved)
            XCTAssertGreaterThan(horizAfterManualY.depthMeters, 0.50)
        }

        // 26. Empty-observation FP64 refinement after applyScaleCalibration(1.04) must retain 624mm (never revert to 600mm)!
        let retainCalEng = GeometryEngineBridge()
        retainCalEng.initializeActivePrimitive(
            centerWorld: SIMD3(0, 0, -1.2), yawRadians: 0, extentsMeters: SIMD3(0.60, 0.80, 0.40))
        _ = retainCalEng.applyScaleCalibration(scaleFactor: 1.04, relativeScaleStd: 0.003, provenanceRootHash: 951)
        let afterEmptyFP64 = retainCalEng.refineFactorGraphFP64(
            faceObservations: [], lengthObservations: [], scaleObservations: [])
        XCTAssertEqual(afterEmptyFP64.widthMeters, 0.624, accuracy: 0.001)
        XCTAssertEqual(afterEmptyFP64.estimatedScale, 1.04, accuracy: 0.001)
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
}
