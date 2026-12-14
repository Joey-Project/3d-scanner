import RoomTwinCore
import SwiftUI

enum S0Tab: String, CaseIterable {
    case capture = "Capture"
    case probes = "Probes"
    case storage = "SSD"
    case uncertainty = "Fit Demo"
}

public struct ContentView: View {
    @StateObject private var capture = ARKitCaptureController()
    @StateObject private var storage = ExternalStorageManager()
    @State private var selectedTab: S0Tab = .capture
    @State private var capabilityProfile: DeviceCapabilityProfile?
    @State private var probeLog: String = "Tap Probe to inspect iPhone 16 Pro hardware"
    @State private var showOLEDFlashPattern = false
    @State private var oledColorIndex = 0
    @State private var unknownBackSurface = false
    @State private var sharedScaleCorrelation = true
    @State private var isCapturingRAW = false
    @State private var shareURL: URL?

    private let opticalProbe = PrecisionOpticalProbe()
    private let oledColors: [Color] = [.black, .red, .green, .blue, .white]

    public init() {}

    private var roiBorderColor: Color {
        if capture.gravityCorrectionMode { return .orange }
        if capture.roiSharpness >= 25.0 { return .green.opacity(0.9) }
        if capture.roiSharpness >= 12.0 { return .yellow.opacity(0.9) }
        return .white.opacity(0.65)
    }

    public var body: some View {
        ZStack {
            MetalCameraView(captureController: capture)
                .ignoresSafeArea()

            GeometryReader { geo in
                Rectangle()
                    .strokeBorder(
                        roiBorderColor,
                        style: StrokeStyle(lineWidth: 2, dash: [8, 6])
                    )
                    .frame(width: geo.size.width * 0.6, height: geo.size.height * 0.6)
                    .position(x: geo.size.width * 0.5, y: geo.size.height * 0.5)
                    .allowsHitTesting(false)
            }

            VStack {
                topHUD
                if capture.cameraAuthState == .denied {
                    HStack {
                        Text("Camera permission denied. Enable Camera access in Settings.")
                            .font(.caption)
                            .foregroundStyle(.white)
                        Spacer()
                        Button("Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                    }
                    .padding(10)
                    .background(.red.opacity(0.75), in: RoundedRectangle(cornerRadius: 10))
                }
                Spacer()
                bottomControlDeck
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            if showOLEDFlashPattern {
                oledPatternOverlay
            }
        }
        .sheet(isPresented: $storage.isPickerPresented) {
            ExternalFolderPicker { url in
                storage.saveAuthorizedDirectory(url)
            }
        }
        .sheet(
            isPresented: Binding(
                get: { shareURL != nil },
                set: { if !$0 { shareURL = nil } }
            )
        ) {
            if let shareURL {
                ActivityShareSheet(items: [shareURL])
            }
        }
        .task {
            let profile = await capture.requestCameraPermissionAndStart()
            capabilityProfile = profile
        }
    }

    private var topHUD: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("RoomTwin S0")
                    .font(.headline).foregroundStyle(.white)
                Text(
                    String(
                        format: "%.0f FPS · Sharp %.0f/100 · KF %d · Ep %d",
                        capture.fps, capture.roiSharpness, capture.capturedCount, capture.currentEpochIndex
                    )
                )
                .font(.caption.monospaced()).foregroundStyle(roiBorderColor)
                Text(capture.lastStatusMessage)
                    .font(.caption2).foregroundStyle(.white.opacity(0.85))
                    .lineLimit(2)
            }
            Spacer()
            Button(capture.isRunning ? "Pause" : "Start") {
                if capture.isRunning {
                    capture.stopSession()
                } else {
                    capture.startSession(with: capabilityProfile)
                }
            }
            .disabled(isCapturingRAW)
            .buttonStyle(.borderedProminent)
            .tint(capture.isRunning ? .orange : .green)
        }
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private var bottomControlDeck: some View {
        VStack(spacing: 10) {
            Picker("Mode", selection: $selectedTab) {
                ForEach(S0Tab.allCases, id: \.self) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)

            switch selectedTab {
            case .capture:
                captureControls
            case .probes:
                probeControls
            case .storage:
                storageControls
            case .uncertainty:
                uncertaintyDemoControls
            }
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private var captureControls: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Button("Capture HEIF") {
                    capture.captureKeyframe()
                }
                .disabled(isCapturingRAW)
                .buttonStyle(.borderedProminent)

                Button("Place Cube") {
                    capture.placeTargetInFrontOfCamera()
                }
                .buttonStyle(.bordered)

                Button("New Epoch") {
                    capture.bumpPlacementEpoch()
                }
                .buttonStyle(.bordered)

                Button("Verify") {
                    capture.commitAndVerifyCurrentBundle()
                }
                .buttonStyle(.bordered)
            }
            .font(.caption)

            Toggle("Gravity Vector Correction Mode (Pitch/Roll Only)", isOn: $capture.gravityCorrectionMode)
                .font(.caption)

            if capture.gravityCorrectionMode {
                VStack(spacing: 4) {
                    HStack {
                        Text(String(format: "Pitch %.1f°", capture.manualPitchDegrees)).font(.caption2.monospaced())
                        Slider(value: $capture.manualPitchDegrees, in: -10...10)
                    }
                    HStack {
                        Text(String(format: "Roll %.1f°", capture.manualRollDegrees)).font(.caption2.monospaced())
                        Slider(value: $capture.manualRollDegrees, in: -10...10)
                    }
                    Button("Reset Gravity Offsets") { capture.resetGravityManualCorrection() }
                        .font(.caption)
                }
            }

            if let summary = capture.latestVerificationSummary {
                Text(summary).font(.caption2.monospaced()).foregroundStyle(.secondary)
            }
        }
    }

    private var probeControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button("HW Probe") {
                    guard !isCapturingRAW else { return }
                    let wasRunning = capture.isRunning
                    if wasRunning { capture.stopSession() }
                    let p = HardwareCapabilityProbe.runProbe(probeRAWFormats: true)
                    capabilityProfile = p
                    let backWide = p.cameras.first {
                        $0.position == "back" && $0.deviceType == "AVCaptureDeviceTypeBuiltInWideAngleCamera"
                    }
                    let rawFlag = backWide.map { "RAW:\($0.supportsBayerRAW)/ProRAW:\($0.supportsAppleProRAW)" } ?? "RAW:n/a"
                    let rtFlag = p.supportsRayTracing
                    let mcFlag = "\(p.supportsMultiCam)(\(p.multiCamSetCount))"
                    probeLog = "\(p.modelIdentifier) | \(p.gpuName) RT:\(rtFlag) | MultiCam:\(mcFlag) | \(rawFlag) | \(p.displayMaxFPS)Hz"
                    if wasRunning { capture.startSession(with: p) }
                }
                .disabled(isCapturingRAW)
                .buttonStyle(.borderedProminent)

                Button(isCapturingRAW ? "RAW..." : "Bayer DNG") {
                    guard !isCapturingRAW else { return }
                    isCapturingRAW = true
                    let wasRunning = capture.isRunning
                    probeLog = "Pausing ARKit & capturing Bayer DNG..."
                    Task {
                        if wasRunning { capture.stopSession() }
                        do {
                            let dng = try await opticalProbe.captureSingleBayerRAW()
                            capture.appendBayerRAWProbe(dng)
                            probeLog = "Captured Bayer DNG: \(dng.count / 1024) KB"
                        } catch {
                            probeLog = "DNG error: \(error.localizedDescription)"
                        }
                        if wasRunning { capture.startSession(with: capabilityProfile) }
                        isCapturingRAW = false
                    }
                }
                .disabled(isCapturingRAW)
                .buttonStyle(.bordered)

                Button("Torch") {
                    Task {
                        do {
                            let res = try await opticalProbe.runTorchStepProbe()
                            probeLog = "Torch: " + res.joined(separator: ", ")
                        } catch {
                            probeLog = "Torch err: \(error.localizedDescription)"
                        }
                    }
                }
                .disabled(isCapturingRAW)
                .buttonStyle(.bordered)

                Button("OLED") {
                    runShortOLEDSequence()
                }
                .buttonStyle(.bordered)
            }

            Text(probeLog)
                .font(.caption2.monospaced())
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var storageControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("External: \(storage.authorizedDirectoryName)")
                    .font(.caption.monospaced())
                Spacer()
                Button("Select SSD") { storage.isPickerPresented = true }
                    .buttonStyle(.bordered)
                    .disabled(storage.isBusy)
            }
            HStack(spacing: 8) {
                Button("32MB Bench") { storage.runWriteReadBenchmark(megabytes: 32) }
                    .buttonStyle(.bordered)
                    .disabled(storage.isBusy)
                Button("Sync SSD") {
                    let committedURL = capture.ensureBundleCommitted()
                    storage.syncBundleToExternal(committedURL)
                }
                .buttonStyle(.borderedProminent)
                .disabled(storage.isBusy)
                Button("Share JSON") {
                    if let url = capture.exportReadableReportJSON() {
                        shareURL = url
                    }
                }
                .buttonStyle(.bordered)
                Button("Share Bundle") {
                    if let url = capture.ensureBundleCommitted() {
                        shareURL = url
                    }
                }
                .buttonStyle(.bordered)
            }
            .font(.caption)
            Text("Bench: \(storage.lastBenchmarkResult)")
                .font(.caption2.monospaced())
                .fixedSize(horizontal: false, vertical: true)
            Text("Sync: \(storage.lastSyncResult)")
                .font(.caption2.monospaced())
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var uncertaintyDemoControls: some View {
        let cov = sharedScaleCorrelation ? 0.000018 : 0.0
        let res = capture.geometryEngine.evaluateClearance1D(
            slotWidthMeters: 1.000,
            slotStdMeters: 0.005,
            objectWidthMeters: 0.992,
            objectStdMeters: 0.004,
            covarianceMetersSq: cov,
            requiredMarginMeters: 0.002,
            hasUnboundedUnknownSurface: unknownBackSurface,
            passThresholdProbability: 0.99
        )
        return VStack(alignment: .leading, spacing: 6) {
            Text("C++20 Clearance Engine (1000±5mm slot vs 992±4mm cabinet, 2mm margin)")
                .font(.caption2.bold())
            Toggle("Unobserved Back Surface (Blocks Certainty)", isOn: $unknownBackSurface).font(.caption)
            Toggle("Shared-Scale Ruler Covariance", isOn: $sharedScaleCorrelation).font(.caption)
            Text(
                String(
                    format: "Decision: %@ | P(fit)=%.1f%% | σ=%.2fmm",
                    res.decision.rawValue, res.passProbability * 100.0, res.clearanceStdDevMeters * 1000.0
                )
            )
            .font(.caption.monospaced())
            .foregroundStyle(res.decision == .pass ? .green : (res.decision == .blockedByUnknown ? .purple : .orange))
        }
    }

    private var oledPatternOverlay: some View {
        oledColors[oledColorIndex % oledColors.count]
            .ignoresSafeArea()
            .overlay(alignment: .bottom) {
                Text("Handheld OLED Short Probe (\(oledColorIndex + 1)/\(oledColors.count))")
                    .font(.caption.monospaced())
                    .padding(8)
                    .background(.black.opacity(0.6), in: Capsule())
                    .foregroundStyle(.white)
                    .padding(.bottom, 40)
            }
    }

    private func runShortOLEDSequence() {
        showOLEDFlashPattern = true
        oledColorIndex = 0
        Task {
            for idx in 0..<oledColors.count {
                oledColorIndex = idx
                try? await Task.sleep(for: .milliseconds(300))
            }
            showOLEDFlashPattern = false
            probeLog = "Completed 1.5s handheld OLED RGBW probe sequence"
        }
    }
}
