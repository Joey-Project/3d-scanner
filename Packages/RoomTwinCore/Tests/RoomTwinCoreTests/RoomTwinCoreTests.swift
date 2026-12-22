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

        // Tier 1 RANSAC tie-breaker: when unflagged anchor A moves 20cm (A/C has 2 inliers ~5mm RMSE) while
        // stationary B/C also has 2 inliers at 0mm RMSE, RANSAC must select B/C (exact identity, 0mm RMSE)!
        let tieWorld = [
            RigidAnchorObservation(anchorId: "A", position: SIMD3(0, 0, 0)),
            RigidAnchorObservation(anchorId: "B", position: SIMD3(2, 0, 0)),
            RigidAnchorObservation(anchorId: "C", position: SIMD3(0, 0, 2)),
        ]
        let tieSub = [
            RigidAnchorObservation(anchorId: "A", position: SIMD3(0.2, 0, 0)),
            RigidAnchorObservation(anchorId: "B", position: SIMD3(2, 0, 0)),
            RigidAnchorObservation(anchorId: "C", position: SIMD3(0, 0, 2)),
        ]
        let tieRes = SubmapRegistrationEngine.attemptTier1AutoAlignment(
            submapId: "sub-tie", submapAnchors: tieSub, worldAnchors: tieWorld)
        XCTAssertEqual(tieRes.outcome, .tier1AutoStaticAligned)
        XCTAssertLessThan(tieRes.inlierRMSE, 1e-4)
        XCTAssertEqual(tieRes.transformWorldFromSubmap.tx, 0.0, accuracy: 1e-4)
        XCTAssertEqual(tieRes.transformWorldFromSubmap.yawRadians, 0.0, accuracy: 1e-4)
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

        // Slightly wider than corridor but within measurement uncertainty -> marginalNeedsRemeasure (NOT definite fail!)
        let uncertainWidthTurn = LayoutCollisionEngine.evaluateCorridorLTurn(
            objectLengthMeters: 1.20, objectLengthStdMeters: 0.008,
            objectWidthMeters: 1.005, objectWidthStdMeters: 0.020,
            corridor1Meters: 1.000, corridor2Meters: 1.200, corridorStdMeters: 0.010
        )
        XCTAssertEqual(uncertainWidthTurn.status, .marginalNeedsRemeasure)
        XCTAssertGreaterThan(uncertainWidthTurn.passProbability, 0.01)

        // Translation-only route: a 0.99m square in 1.00m x 1.00m corridors can slide without rotating (marginal, NOT fail!)
        let slideSquare = LayoutCollisionEngine.evaluateCorridorLTurn(
            objectLengthMeters: 0.99, objectLengthStdMeters: 0.008,
            objectWidthMeters: 0.99, objectWidthStdMeters: 0.008,
            corridor1Meters: 1.00, corridor2Meters: 1.00, corridorStdMeters: 0.010
        )
        XCTAssertEqual(slideSquare.status, .marginalNeedsRemeasure)
        let smallSquare = LayoutCollisionEngine.evaluateCorridorLTurn(
            objectLengthMeters: 0.90, objectLengthStdMeters: 0.008,
            objectWidthMeters: 0.90, objectWidthStdMeters: 0.008,
            corridor1Meters: 1.00, corridor2Meters: 1.00, corridorStdMeters: 0.010
        )
        XCTAssertEqual(smallSquare.status, .pass)
        // Joint probability across both arms: 0.975m ± 1mm in 1.00m ± 10mm corridors -> each 99.36%, joint 98.72% -> marginal!
        let jointSquare = LayoutCollisionEngine.evaluateCorridorLTurn(
            objectLengthMeters: 0.975, objectLengthStdMeters: 0.001,
            objectWidthMeters: 0.975, objectWidthStdMeters: 0.001,
            corridor1Meters: 1.00, corridor2Meters: 1.00, corridorStdMeters: 0.010
        )
        XCTAssertEqual(jointSquare.status, .marginalNeedsRemeasure)

        // Concave inward wall notch approaching middle of a wide cabinet edge within 10mm (< 16mm wall margin) -> marginal!
        let notchRoom = RoomShellRecord(
            widthMeters: 4.0, depthMeters: 4.0, heightMeters: 2.6, wallStdMeters: 0.008,
            footprintPolygon: [
                RoomPoint2D(x: -2.0, z: -2.0), RoomPoint2D(x: 2.0, z: -2.0),
                RoomPoint2D(x: 2.0, z: 2.0), RoomPoint2D(x: 0.2, z: 2.0),
                RoomPoint2D(x: 0.2, z: 0.01), RoomPoint2D(x: -0.2, z: 0.01),
                RoomPoint2D(x: -0.2, z: 2.0), RoomPoint2D(x: -2.0, z: 2.0),
            ]
        )
        let wideCabinet = RoomObjectInstance(
            id: "wide", assetId: "w", name: "长柜", roomId: notchRoom.id,
            xMeters: 0.0, yMeters: 0.0, zMeters: -0.20,
            widthMeters: 2.0, heightMeters: 0.8, depthMeters: 0.40,
            widthStdMeters: 0.001, heightStdMeters: 0.001, depthStdMeters: 0.001
        )
        let notchRep = LayoutCollisionEngine.evaluateRoomLayout(room: notchRoom, instances: [wideCabinet])
        XCTAssertEqual(notchRep["wide"]?.status, .marginalNeedsRemeasure)

        // Two 1.00m cabinets with 5cm width std at centers 0.99m apart (1cm nominal overlap < 2*sigma) -> marginal, NOT definite fail!
        let uncA = RoomObjectInstance(
            id: "uncA", assetId: "ua", name: "柜A", roomId: room.id,
            xMeters: -0.495, yMeters: 0.0, zMeters: 0.0,
            widthMeters: 1.00, heightMeters: 0.80, depthMeters: 0.40,
            widthStdMeters: 0.05
        )
        let uncB = RoomObjectInstance(
            id: "uncB", assetId: "ub", name: "柜B", roomId: room.id,
            xMeters: 0.495, yMeters: 0.0, zMeters: 0.0,
            widthMeters: 1.00, heightMeters: 0.80, depthMeters: 0.40,
            widthStdMeters: 0.05
        )
        let uncRep = LayoutCollisionEngine.evaluateRoomLayout(room: room, instances: [uncA, uncB])
        XCTAssertEqual(uncRep["uncA"]?.status, .marginalNeedsRemeasure)
        XCTAssertEqual(uncRep["uncB"]?.status, .marginalNeedsRemeasure)

        // Wall uncertainty check: 4m room with 20mm wallStd (wallMargin = 40mm); 1m object at X = 1.51m extends
        // only 8mm past nominal X = 2.0m (well inside 40mm wall uncertainty) -> marginal; at X = 1.55m (48mm > 40mm) -> fail!
        let uncWallRoom = RoomShellRecord(widthMeters: 4.0, depthMeters: 4.0, heightMeters: 2.6, wallStdMeters: 0.020)
        let wallMarginalObj = RoomObjectInstance(
            id: "wm", assetId: "wm", name: "贴墙柜", roomId: uncWallRoom.id,
            xMeters: 1.51, yMeters: 0.0, zMeters: 0.0,
            widthMeters: 1.00, heightMeters: 0.80, depthMeters: 0.40,
            widthStdMeters: 0.001, heightStdMeters: 0.001, depthStdMeters: 0.001
        )
        let wallDefiniteObj = RoomObjectInstance(
            id: "wd", assetId: "wd", name: "穿墙柜", roomId: uncWallRoom.id,
            xMeters: 1.55, yMeters: 0.0, zMeters: 0.0,
            widthMeters: 1.00, heightMeters: 0.80, depthMeters: 0.40,
            widthStdMeters: 0.001, heightStdMeters: 0.001, depthStdMeters: 0.001
        )
        let wallMarginalRep = LayoutCollisionEngine.evaluateRoomLayout(room: uncWallRoom, instances: [wallMarginalObj])
        let wallDefiniteRep = LayoutCollisionEngine.evaluateRoomLayout(room: uncWallRoom, instances: [wallDefiniteObj])
        XCTAssertEqual(wallMarginalRep["wm"]?.status, .marginalNeedsRemeasure)
        XCTAssertEqual(wallDefiniteRep["wd"]?.status, .fail)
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

        // Single-surface planar instance with placeholder 0.04m depth must export depthObserved == false!
        let planarInst = RoomObjectInstance(
            id: "door-1", assetId: "d", name: "入户门", roomId: room.id,
            widthMeters: 0.90, heightMeters: 2.05, depthMeters: 0.04,
            depthObserved: false, hasUnboundedUnknownFace: true
        )
        let planarJSON = try RoomGeometryExporter.exportJSONReport(title: "PlanarReport", instances: [planarInst])
        let planarDecoded = try JSONDecoder().decode(ExportedReportSummary.self, from: planarJSON)
        XCTAssertEqual(planarDecoded.items.first?.depthObserved, false)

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

        // 4. PersonalAssetStore preserves optional fittedShape across CBOR save/reload!
        let shapeEng = GeometryEngineBridge()
        var planePts: [SIMD3<Double>] = []
        for ix in 0..<8 {
            for iz in 0..<8 {
                planePts.append(SIMD3(-0.5 + Double(ix) / 7.0, 0.75, -1.3 + Double(iz) / 7.0 * 0.6))
            }
        }
        let tableShape = shapeEng.fitMultiShape(
            worldPoints: planePts,
            seedWorldPos: SIMD3(0, 0.75, -1.0),
            seedNormalWorld: SIMD3(0, 1, 0),
            requestedKind: .planar,
            cameraWorldPos: SIMD3(0, 1.5, -0.3)
        )
        let tmpAssetURL = FileManager.default.temporaryDirectory.appendingPathComponent("fitted-shape-\(UUID().uuidString).cbor")
        defer { try? FileManager.default.removeItem(at: tmpAssetURL) }
        let assetStore = PersonalAssetStore(fileURL: tmpAssetURL)
        _ = try assetStore.upsert(
            PersonalObjectAsset(name: "餐桌", primitive: tableShape.boxState, fittedShape: tableShape)
        )
        let reloadedAssets = try assetStore.loadAll()
        XCTAssertEqual(reloadedAssets.first?.fittedShape?.detectedKind, .planar)
        XCTAssertEqual(reloadedAssets.first?.fittedShape?.planeWidthMeters ?? 0, tableShape.planeWidthMeters, accuracy: 1e-6)

        // 4b. Horizontal tabletop OBJ export uses intrinsic plane dimensions (1.0 x 0.6m), NOT 20mm thickness!
        let tableOBJ = RoomGeometryExporter.exportAssetOBJ(
            asset: reloadedAssets[0], shapeKind: .planar, depthObserved: false)
        var tMinY = Double.greatestFiniteMagnitude
        var tMaxY = -Double.greatestFiniteMagnitude
        for line in tableOBJ.split(separator: "\n") {
            let parts = line.split(separator: " ")
            if parts.first == "v", parts.count == 4, let y = Double(parts[2]) {
                tMinY = min(tMinY, y)
                tMaxY = max(tMaxY, y)
            }
        }
        XCTAssertGreaterThan(tMaxY - tMinY, 0.55)

        // 4c. RoomFootprintExtractor selects lowest supported floor cluster (0m) even when 100 tabletop points sit at 0.8m!
        var floorSamples: [SIMD3<Double>] = []
        for i in 0..<20 {
            floorSamples.append(SIMD3(Double(i % 5) * 0.4, 0.0, Double(i / 5) * 0.4))
        }
        for i in 0..<100 {
            floorSamples.append(SIMD3(Double(i % 10) * 0.2, 0.80, Double(i / 10) * 0.2))
        }
        let extractedFloor = RoomFootprintExtractor.extract(
            floorPointsWorld: floorSamples,
            wallPointsWorld: [],
            allYsWorld: floorSamples.map(\.y) + [2.6],
            style: .orthogonalPolygon
        )
        XCTAssertNotNil(extractedFloor)
        XCTAssertEqual(extractedFloor?.floorYWorld ?? 99, 0.0, accuracy: 0.05)

        // 4d. Partial 1m x 1m central floor patch inside 4m x 4m scanned perimeter walls must size grid to full 4m x 4m!
        var centerFloor: [SIMD3<Double>] = []
        for ix in 0..<6 {
            for iz in 0..<6 {
                centerFloor.append(SIMD3(-0.5 + Double(ix) * 0.2, 0.0, -0.5 + Double(iz) * 0.2))
            }
        }
        var perimWalls: [SIMD3<Double>] = []
        for s in 0..<20 {
            let t = -2.0 + Double(s) * (4.0 / 19.0)
            perimWalls.append(SIMD3(t, 1.0, -2.0))
            perimWalls.append(SIMD3(t, 1.0, 2.0))
            perimWalls.append(SIMD3(-2.0, 1.0, t))
            perimWalls.append(SIMD3(2.0, 1.0, t))
        }
        let walledRoom = RoomFootprintExtractor.extract(
            floorPointsWorld: centerFloor,
            wallPointsWorld: perimWalls,
            allYsWorld: [0.0, 2.6],
            style: .orthogonalPolygon
        )
        XCTAssertNotNil(walledRoom)
        XCTAssertGreaterThan(walledRoom?.widthMeters ?? 0, 3.6)
        XCTAssertGreaterThan(walledRoom?.depthMeters ?? 0, 3.6)

        // 5. Tier 2 manual alignment rejects mismatched feature-pair distances (> 80mm RMSE)
        let rejectedTier2 = SubmapRegistrationEngine.applyTier2ManualPointAlignment(
            submapId: "sub-bad",
            pickedSubmapPoints: [SIMD3(0, 0, 0), SIMD3(1.0, 0, 0)],
            pickedWorldPoints: [SIMD3(0, 0, 0), SIMD3(3.0, 0, 0)]
        )
        XCTAssertEqual(rejectedTier2.outcome, .tier3IndependentSubmap)

        // 6. Ceiling-height collision check catches tall cabinet exceeding room.heightMeters
        let tallItem = RoomObjectInstance(
            id: "tall", assetId: "a", name: "超高衣柜", roomId: room.id,
            xMeters: 0, yMeters: 0, zMeters: 0,
            widthMeters: 0.80, heightMeters: 3.00, depthMeters: 0.50
        )
        let tallRep = LayoutCollisionEngine.evaluateRoomLayout(room: room, instances: [tallItem])
        XCTAssertEqual(tallRep["tall"]?.status, .fail)

        // 6b. Instance with hasUnboundedUnknownFace must never return .pass even when clear of walls!
        let unknownFaceItem = RoomObjectInstance(
            id: "unk", assetId: "a", name: "单面柜", roomId: room.id,
            xMeters: 0, yMeters: 0, zMeters: 0,
            widthMeters: 0.60, heightMeters: 0.80, depthMeters: 0.35,
            hasUnboundedUnknownFace: true
        )
        let unkRep = LayoutCollisionEngine.evaluateRoomLayout(room: room, instances: [unknownFaceItem])
        XCTAssertEqual(unkRep["unk"]?.status, .blockedByUnknown)

        // 6c. Exported room OBJ with a marked doorway splits the perimeter wall and leaves a hollow passage!
        var roomWithDoor = room
        roomWithDoor.openings = [
            RoomOpeningRecord(
                kind: .doorway,
                label: "入口门",
                startX: -0.45,
                startZ: -room.depthMeters * 0.5,
                endX: 0.45,
                endZ: -room.depthMeters * 0.5,
                floorOffsetMeters: 0.0,
                heightMeters: 2.05
            )
        ]
        let doorRoomOBJ = RoomGeometryExporter.exportRoomOBJ(room: roomWithDoor, instances: [])
        XCTAssertTrue(doorRoomOBJ.contains("Opening_1_Lintel_"))
        XCTAssertTrue(doorRoomOBJ.contains("_Seg1"))
        XCTAssertTrue(doorRoomOBJ.contains("_Seg2"))
        // Verify exported room floor triangles face strictly upward (+Y) into the room interior!
        var floorVerts: [SIMD3<Double>] = []
        var inFloor = false
        var floorTriChecked = 0
        for line in doorRoomOBJ.split(separator: "\n") {
            if line.hasPrefix("o RoomFloor_") {
                inFloor = true
                continue
            } else if line.hasPrefix("o ") {
                inFloor = false
            }
            let parts = line.split(separator: " ")
            if parts.first == "v", parts.count == 4,
                let x = Double(parts[1]), let y = Double(parts[2]), let z = Double(parts[3])
            {
                floorVerts.append(SIMD3(x, y, z))
            } else if inFloor, parts.first == "f", parts.count == 4,
                let i0 = Int(parts[1]), let i1 = Int(parts[2]), let i2 = Int(parts[3])
            {
                let e1 = floorVerts[i1 - 1] - floorVerts[i0 - 1]
                let e2 = floorVerts[i2 - 1] - floorVerts[i0 - 1]
                XCTAssertGreaterThan(simd_cross(e1, e2).y, 0.0)
                floorTriChecked += 1
            }
        }
        XCTAssertGreaterThanOrEqual(floorTriChecked, 2)

        // 6d. Pairwise vertical uncertainty: cabinet ending at 1.00 ± 0.02m below shelf starting at 1.01m -> marginal!
        let lowCab = RoomObjectInstance(
            id: "cab", assetId: "a", name: "矮柜", roomId: room.id,
            xMeters: 0, yMeters: 0.0, zMeters: 0,
            widthMeters: 0.60, heightMeters: 1.00, depthMeters: 0.35,
            heightStdMeters: 0.020
        )
        let wallShelf = RoomObjectInstance(
            id: "shelf", assetId: "b", name: "吊柜", roomId: room.id,
            xMeters: 0, yMeters: 1.01, zMeters: 0,
            widthMeters: 0.60, heightMeters: 0.40, depthMeters: 0.35,
            heightStdMeters: 0.010
        )
        let vertRep = LayoutCollisionEngine.evaluateRoomLayout(room: room, instances: [lowCab, wallShelf])
        XCTAssertEqual(vertRep["cab"]?.status, .marginalNeedsRemeasure)

        // 6e. OpticalSurfacePointFilter anchored to seeded frame keeps 10 frame points even with 90 behind-glass points!
        var glassPts: [SIMD3<Double>] = []
        for i in 0..<10 {
            glassPts.append(SIMD3(Double(i) * 0.05, 0.0, -1.00))
        }
        for i in 0..<90 {
            glassPts.append(SIMD3(Double(i % 10) * 0.05, Double(i / 10) * 0.05, -2.00))
        }
        let glassFiltered = OpticalSurfacePointFilter.filterPoints(
            glassPts,
            seedWorldPos: SIMD3(0.2, 0.0, -1.00),
            seedNormalWorld: SIMD3(0, 0, 1),
            opticalKind: .glassWindow,
            cameraWorldPos: SIMD3(0.2, 0.0, 0.0)
        )
        XCTAssertEqual(glassFiltered.count, 10)
        XCTAssertTrue(glassFiltered.allSatisfy { abs($0.z + 1.0) < 0.02 })

        // Sparse frame (5 points) + 25 behind-glass wall points must NEVER fall back to returning all 30 phantom points!
        var sparseGlassPts: [SIMD3<Double>] = []
        for i in 0..<5 { sparseGlassPts.append(SIMD3(Double(i) * 0.05, 0.0, -1.00)) }
        for i in 0..<25 { sparseGlassPts.append(SIMD3(Double(i % 5) * 0.05, Double(i / 5) * 0.05, -2.00)) }
        let sparseFiltered = OpticalSurfacePointFilter.filterPoints(
            sparseGlassPts,
            seedWorldPos: SIMD3(0.1, 0.0, -1.00),
            seedNormalWorld: SIMD3(0, 0, 1),
            opticalKind: .mirror,
            cameraWorldPos: SIMD3(0.1, 0.0, 0.0)
        )
        XCTAssertLessThan(sparseFiltered.count, 8)
        XCTAssertTrue(sparseFiltered.allSatisfy { abs($0.z + 1.0) < 0.02 })

        // 7. Exported cylinder OBJ has strictly outward-facing winding (positive signed volume)
        let cylOBJ = RoomGeometryExporter.exportAssetOBJ(asset: asset, shapeKind: .cylinder, depthObserved: true)
        var verts: [SIMD3<Double>] = []
        var signedVol6 = 0.0
        for line in cylOBJ.split(separator: "\n") {
            let parts = line.split(separator: " ")
            if parts.first == "v", parts.count == 4,
                let x = Double(parts[1]), let y = Double(parts[2]), let z = Double(parts[3])
            {
                verts.append(SIMD3(x, y, z))
            } else if parts.first == "f", parts.count >= 4 {
                let idxs = parts.dropFirst().compactMap { Int($0).map { $0 - 1 } }
                if idxs.count >= 3 {
                    let v0 = verts[idxs[0]]
                    for k in 1..<(idxs.count - 1) {
                        signedVol6 += simd_dot(v0, simd_cross(verts[idxs[k]], verts[idxs[k + 1]]))
                    }
                }
            }
        }
        XCTAssertGreaterThan(signedVol6, 0.0)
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

    func testManhattanYawOnLShapedCabinetAndConcaveUShapedCorridorFootprint() throws {
        // 1. L-shaped partial scan of a shoe cabinet rotated by 32° (only Front + Left side scanned!).
        // Old XZ PCA tilted diagonally (~35°) and misclassified as Freeform; Manhattan 90° fit must recover Box & true dimensions!
        let trueYaw = 32.0 * Double.pi / 180.0
        let c = cos(trueYaw), s = sin(trueYaw)
        let center = SIMD3<Double>(0.0, 0.5, -1.6)
        func toW(_ lx: Double, _ ly: Double, _ lz: Double) -> SIMD3<Double> {
            center + SIMD3(c * lx + s * lz, ly, -s * lx + c * lz)
        }
        var lPts: [SIMD3<Double>] = []
        let w = 0.86, h = 1.05, d = 0.38
        // Front face (+Z = +d/2)
        for ix in 0..<10 {
            for iy in 0..<8 {
                let lx = -w * 0.5 + (Double(ix) / 9.0) * w
                let ly = -h * 0.5 + (Double(iy) / 7.0) * h
                lPts.append(toW(lx, ly, d * 0.5))
            }
        }
        // Left face (-X = -w/2)
        for iz in 0..<6 {
            for iy in 0..<8 {
                let lz = -d * 0.5 + (Double(iz) / 5.0) * d
                let ly = -h * 0.5 + (Double(iy) / 7.0) * h
                lPts.append(toW(-w * 0.5, ly, lz))
            }
        }
        // Top face (with a tiny clutter bump on top)
        for ix in 0..<6 {
            for iz in 0..<4 {
                let lx = -w * 0.5 + (Double(ix) / 5.0) * w
                let lz = -d * 0.5 + (Double(iz) / 3.0) * d
                lPts.append(toW(lx, h * 0.5, lz))
            }
        }
        let engine = GeometryEngineBridge()
        let fit = engine.fitMultiShape(
            worldPoints: lPts,
            seedWorldPos: toW(0, 0, d * 0.5),
            seedNormalWorld: SIMD3(s, 0, c),
            requestedKind: .auto,
            cameraWorldPos: toW(-0.6, 0.2, 1.4)
        )
        XCTAssertEqual(fit.detectedKind, .box)
        let dims = [fit.widthMeters, fit.depthMeters].sorted()
        XCTAssertEqual(dims[0], 0.38, accuracy: 0.04)
        XCTAssertEqual(dims[1], 0.86, accuracy: 0.04)

        // 2. Concave U-shaped ("凹字形") corridor footprint extraction & polygon collision check!
        // Corridor spans x in [-2.5, 2.5], z in [-2.0, 2.0], EXCEPT middle cutout x in [-1.0, 1.0], z in [-0.2, 2.0] is solid wall!
        var floorPts: [SIMD3<Double>] = []
        var wallPts: [SIMD3<Double>] = []
        for ix in 0..<50 {
            let x = -2.5 + Double(ix) * 0.10
            for iz in 0..<40 {
                let z = -2.0 + Double(iz) * 0.10
                let inCutout = (x > -1.0 && x < 1.0 && z > -0.2)
                if !inCutout {
                    floorPts.append(SIMD3(x, 0.0, z))
                }
            }
        }
        wallPts.append(contentsOf: [SIMD3(-2.5, 2.5, -2.0), SIMD3(2.5, 2.5, 2.0)])

        let extracted = try XCTUnwrap(
            RoomFootprintExtractor.extract(
                floorPointsWorld: floorPts,
                wallPointsWorld: wallPts,
                allYsWorld: [0.0, 2.55],
                style: .orthogonalPolygon
            )
        )
        // Must have >= 6 vertices for a concave U-shape (NOT collapsed to a 4-vertex rectangle!)
        XCTAssertGreaterThanOrEqual(extracted.polygonRoomXZ.count, 6)

        let room = RoomShellRecord(
            widthMeters: extracted.widthMeters,
            depthMeters: extracted.depthMeters,
            heightMeters: extracted.heightMeters,
            footprintPolygon: extracted.polygonRoomXZ,
            footprintStyle: .orthogonalPolygon,
            openings: [
                RoomOpeningRecord(kind: .doorway, label: "入户门", startX: -2.5, startZ: 0.5, endX: -2.5, endZ: 1.4)
            ]
        )
        // Furniture inside the left corridor arm (x = -1.75, z = 0.8) -> PASS!
        let insideArm = RoomObjectInstance(
            id: "arm", assetId: "a1", name: "鞋柜", xMeters: -1.75, zMeters: 0.8,
            widthMeters: 0.6, heightMeters: 1.0, depthMeters: 0.35)
        // Furniture placed inside the concave U cutout (x = 0.0, z = 1.0) -> MUST FAIL!
        let insideCutout = RoomObjectInstance(
            id: "cutout", assetId: "a2", name: "非法穿墙柜", xMeters: 0.0, zMeters: 1.0,
            widthMeters: 0.6, heightMeters: 1.0, depthMeters: 0.35)
        let reports = LayoutCollisionEngine.evaluateRoomLayout(room: room, instances: [insideArm, insideCutout])
        XCTAssertEqual(reports["arm"]?.status, .pass)
        XCTAssertEqual(reports["cutout"]?.status, .fail)

        // Room OBJ export includes actual polygon walls and marked opening
        let obj = RoomGeometryExporter.exportRoomOBJ(room: room, instances: [insideArm])
        XCTAssertTrue(obj.contains("RoomWall_6"))
        XCTAssertTrue(obj.contains("Opening_1_"))

        // Optical front-plane predicate must reject behind-mirror phantom vertices identically to filterPoints
        var mirrorPts: [SIMD3<Double>] = []
        for ix in 0..<4 {
            for iy in 0..<4 {
                mirrorPts.append(SIMD3(Double(ix) * 0.1, Double(iy) * 0.1, -1.0))  // front pane
                mirrorPts.append(SIMD3(Double(ix) * 0.1, Double(iy) * 0.1, -2.5))  // behind-mirror phantom
            }
        }
        let opticalPred = try XCTUnwrap(
            OpticalSurfacePointFilter.makeFrontPlanePredicate(
                from: mirrorPts,
                seedWorldPos: SIMD3(0.15, 0.15, -1.0),
                seedNormalWorld: SIMD3(0, 0, 1),
                opticalKind: .mirror,
                cameraWorldPos: SIMD3(0.15, 0.15, 0.0)
            )
        )
        XCTAssertTrue(opticalPred(SIMD3(0.1, 0.1, -1.0)))
        XCTAssertFalse(opticalPred(SIMD3(0.1, 0.1, -2.5)))

        // Choosing addAsSeparateObject must leave the existing instance unmodified
        let existingBox = RoomObjectInstance(
            id: "existing-1", assetId: "a1", name: "左侧小柜", xMeters: 0.0, yMeters: 0.0, zMeters: 0.0,
            widthMeters: 0.20, heightMeters: 0.40, depthMeters: 0.20)
        let keptExisting = ChangeDetectionEngine.applyResolution(
            .addAsSeparateObject,
            to: existingBox,
            observedPosition: SIMD3(0.30, 0.0, 0.0),
            observedYawRadians: 0.2,
            epochId: "epoch-2"
        )
        XCTAssertEqual(keptExisting, existingBox)

        // Stacked doorway (Y=0..2.05) + transom window (Y=2.20..2.50) sharing the same horizontal span on a wall
        // must both stay completely hollow (neither wall segment may span across Y=1.0m or Y=2.35m in the cutout X)!
        let stackedRoom = RoomShellRecord(
            widthMeters: 4.0, depthMeters: 4.0, heightMeters: 2.60,
            openings: [
                RoomOpeningRecord(
                    kind: .doorway, label: "入户门",
                    startX: -0.5, startZ: -2.0, endX: 0.5, endZ: -2.0,
                    floorOffsetMeters: 0.0, heightMeters: 2.05
                ),
                RoomOpeningRecord(
                    kind: .window, label: "门上亮窗",
                    startX: -0.5, startZ: -2.0, endX: 0.5, endZ: -2.0,
                    floorOffsetMeters: 2.20, heightMeters: 0.30
                ),
            ]
        )
        let stackedOBJ = RoomGeometryExporter.exportRoomOBJ(room: stackedRoom, instances: [])
        XCTAssertTrue(stackedOBJ.contains("Opening_1_Jambs_"))
        XCTAssertTrue(stackedOBJ.contains("Opening_2_Jambs_"))
        // Verify NO wall, sill, or lintel slab seals the doorway (Y=1.0) or transom (Y=2.35) inside X in (-0.4, 0.4)
        var currentObj = ""
        var objVerts: [SIMD3<Double>] = []
        func checkSlabDoesNotSeal(_ name: String, _ vs: [SIMD3<Double>]) {
            guard !name.isEmpty, !name.hasPrefix("RoomFloor_"), !name.contains("_Jambs_"), !vs.isEmpty else { return }
            let minX = vs.map(\.x).min() ?? 0
            let maxX = vs.map(\.x).max() ?? 0
            let minY = vs.map(\.y).min() ?? 0
            let maxY = vs.map(\.y).max() ?? 0
            let minZ = vs.map(\.z).min() ?? 0
            if minZ < -1.8 && minX < 0.0 && maxX > 0.0 {
                XCTAssertFalse(minY < 1.0 && maxY > 1.0, "Slab \(name) sealed doorway void")
                XCTAssertFalse(minY < 2.35 && maxY > 2.35, "Slab \(name) sealed transom void")
            }
        }
        for line in stackedOBJ.split(separator: "\n") {
            if line.hasPrefix("o ") {
                checkSlabDoesNotSeal(currentObj, objVerts)
                currentObj = String(line.dropFirst(2))
                objVerts.removeAll()
            } else if line.hasPrefix("v ") {
                let p = line.split(separator: " ")
                if p.count == 4, let x = Double(p[1]), let y = Double(p[2]), let z = Double(p[3]) {
                    objVerts.append(SIMD3(x, y, z))
                }
            }
        }
        checkSlabDoesNotSeal(currentObj, objVerts)
    }

    func testS2GravityPlacementWallFaceSnapStackingAndConcaveTriangulation() throws {
        // 1. Face-selectable wall snapping on North wall (z = -2.0, inward normal = (0, +1))
        let room = RoomShellRecord(widthMeters: 4.0, depthMeters: 4.0, heightMeters: 2.60)
        let cabinet = RoomObjectInstance(
            id: "cab-1", assetId: "a1", name: "玄关鞋柜", roomId: room.id,
            xMeters: 0.2, yMeters: 0.0, zMeters: -1.4,
            widthMeters: 1.20, heightMeters: 1.00, depthMeters: 0.40
        )

        let backSnap = try XCTUnwrap(
            PlacementGravityEngine.snapToNearestRoomWall(instance: cabinet, room: room, wallFace: .backNegZ, gapMeters: 0.005)
        )
        // Center Z = -2.0 + depth/2 + 0.005 = -1.795, yaw = 0 (front +Z faces into room!)
        XCTAssertEqual(backSnap.zMeters, -1.795, accuracy: 1e-4)
        XCTAssertEqual(backSnap.yawRadians, 0.0, accuracy: 1e-4)

        let rightSnap = try XCTUnwrap(
            PlacementGravityEngine.snapToNearestRoomWall(instance: cabinet, room: room, wallFace: .rightPosX, gapMeters: 0.005)
        )
        // Side-flush uses width/2 = 0.60 -> center Z = -2.0 + 0.60 + 0.005 = -1.395, yaw = +pi/2!
        XCTAssertEqual(rightSnap.zMeters, -1.395, accuracy: 1e-4)
        XCTAssertEqual(rightSnap.yawRadians, Double.pi * 0.5, accuracy: 1e-4)

        // 2. Gravity enforcement: floorGravity never floats; stackOnSupport lands on desk top (0.75m), or floor when moved off!
        let desk = RoomObjectInstance(
            id: "desk", assetId: "a2", name: "书桌", roomId: room.id,
            xMeters: 0.0, yMeters: 0.0, zMeters: 0.0,
            widthMeters: 1.40, heightMeters: 0.75, depthMeters: 0.70
        )
        let monitor = RoomObjectInstance(
            id: "mon", assetId: "a3", name: "收纳箱", roomId: room.id,
            xMeters: 0.1, yMeters: 1.5, zMeters: 0.05,
            widthMeters: 0.40, heightMeters: 0.30, depthMeters: 0.30
        )
        let floorDrop = PlacementGravityEngine.resolveGravityElevation(
            for: monitor, among: [desk, monitor], ceilingY: room.heightMeters, mode: .floorGravity)
        XCTAssertEqual(floorDrop.yMeters, 0.0, accuracy: 1e-6)

        let stacked = PlacementGravityEngine.resolveGravityElevation(
            for: monitor, among: [desk, monitor], ceilingY: room.heightMeters, mode: .stackOnSupport)
        XCTAssertTrue(stacked.isStackedOnFurniture)
        XCTAssertEqual(stacked.yMeters, 0.75, accuracy: 1e-6)
        XCTAssertEqual(stacked.supportName, "书桌")

        var monitorOffDesk = monitor
        monitorOffDesk.xMeters = 1.5
        let droppedOffDesk = PlacementGravityEngine.resolveGravityElevation(
            for: monitorOffDesk, among: [desk, monitorOffDesk], ceilingY: room.heightMeters, mode: .stackOnSupport)
        XCTAssertFalse(droppedOffDesk.isStackedOnFurniture)
        XCTAssertEqual(droppedOffDesk.yMeters, 0.0, accuracy: 1e-6)

        // Wall-mounted mode clamps elevation safely under ceiling
        let wallMounted = PlacementGravityEngine.resolveGravityElevation(
            for: monitor, among: [desk, monitor], ceilingY: room.heightMeters, mode: .wallMounted, requestedElevationY: 3.0)
        XCTAssertEqual(wallMounted.yMeters, 2.30, accuracy: 1e-6)

        // 3. Concave U-shaped polygon ear-clipping triangulation produces exact area (n - 2 = 6 triangles)
        let uPoly: [SIMD2<Double>] = [
            SIMD2(-2, -2), SIMD2(2, -2), SIMD2(2, 2), SIMD2(1, 2),
            SIMD2(1, 0), SIMD2(-1, 0), SIMD2(-1, 2), SIMD2(-2, 2),
        ]
        let tris = PlacementGravityEngine.triangulateSimplePolygonXZ(uPoly)
        XCTAssertEqual(tris.count, uPoly.count - 2)
        var areaSum = 0.0
        for (i0, i1, i2) in tris {
            let a = uPoly[i0], b = uPoly[i1], c = uPoly[i2]
            areaSum += 0.5 * abs((b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x))
        }
        // Full 4x4=16 minus 2x2=4 cutout = 12.0 m^2 exactly!
        XCTAssertEqual(areaSum, 12.0, accuracy: 1e-6)
    }
}
