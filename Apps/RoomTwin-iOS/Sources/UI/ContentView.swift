import RoomTwinCore
import SwiftUI

enum S1Tab: String, CaseIterable {
    case scan = "Scan"
    case ruler = "Ruler"
    case edit = "Edit"
    case library = "Library"
    case fit = "Fit"
    case tools = "Tools"
}

public struct ContentView: View {
    @StateObject private var capture = ARKitCaptureController()
    @StateObject private var storage = ExternalStorageManager()
    @State private var selectedTab: S1Tab = .scan
    @State private var capabilityProfile: DeviceCapabilityProfile?
    @State private var probeLog: String = "Hardware & optical probes ready"
    @State private var showOLEDFlashPattern = false
    @State private var oledColorIndex = 0
    @State private var isCapturingRAW = false
    @State private var shareURL: URL?

    // Ruler & Stationery calibration state
    @State private var showAddToolSheet: Bool = false
    @State private var customToolName: String = "My Desk Ruler"
    @State private var customToolKind: CalibrationToolKind = .steelRuler
    @State private var customToolLengthMM: String = "300"
    @State private var customToolThicknessMM: String = "1.0"
    @State private var customToolToleranceMM: String = "0.5"
    @State private var customToolParentId: String = ""
    @State private var activeCutDragStart: CGPoint?
    @State private var activeCutDragEnd: CGPoint?

    // Edit tab state
    @State private var selectedFace: PrimitiveFace = .backNegZ
    @State private var hypothesisOffsetMM: Double = 25.0
    @State private var rulerAxis: Int = 0  // 0=W, 1=H, 2=D
    @State private var rulerInputMM: String = "600"

    // Library tab state
    @State private var newAssetName: String = ""
    @State private var newAssetRigidity: ObjectRigidity = .static
    @State private var newAssetIsReference: Bool = false
    @State private var showAddRefSheet: Bool = false
    @State private var refName: String = "Everyday Box"
    @State private var refW: String = "300"
    @State private var refH: String = "200"
    @State private var refD: String = "150"

    private let opticalProbe = PrecisionOpticalProbe()
    private let oledColors: [Color] = [.black, .red, .green, .blue, .white]

    public init() {}

    private var roiBorderColor: Color {
        if capture.gravityCorrectionMode { return .orange }
        if capture.autoCapturePhase == .stabilising || capture.autoCapturePhase == .capturing { return .green }
        if capture.roiSharpness >= 25.0 { return .green.opacity(0.85) }
        if capture.roiSharpness >= 12.0 { return .yellow.opacity(0.9) }
        return .white.opacity(0.6)
    }

    public var body: some View {
        ZStack {
            // Pure Metal zero-copy camera + live 3D geometry overlay viewport
            MetalCameraView(captureController: capture)
                .ignoresSafeArea()

            // Focus-ROI active zone indicator + interactive touch layer for Ruler 2-point taps & 2D Cut drag
            GeometryReader { geo in
                ZStack {
                    Rectangle()
                        .strokeBorder(
                            roiBorderColor,
                            style: StrokeStyle(lineWidth: 2, dash: [8, 6])
                        )
                        .frame(width: geo.size.width * 0.6, height: geo.size.height * 0.52)
                        .position(x: geo.size.width * 0.5, y: geo.size.height * 0.44)
                        .allowsHitTesting(false)

                    // 2D Ruler tap pins
                    ForEach(Array(capture.rulerTapScreenPoints.enumerated()), id: \.offset) { idx, normPt in
                        Circle()
                            .fill(Color.yellow)
                            .frame(width: 14, height: 14)
                            .overlay(
                                Text(idx == 0 ? "A" : "B")
                                    .font(.system(size: 8, weight: .bold))
                                    .foregroundStyle(.black)
                            )
                            .position(x: normPt.x * geo.size.width, y: normPt.y * geo.size.height)
                            .allowsHitTesting(false)
                    }

                    // 2D Cut line visualization (active drag or committed)
                    if let line = activeCutDragLine(in: geo.size) {
                        Path { p in
                            p.move(to: line.0)
                            p.addLine(to: line.1)
                        }
                        .stroke(Color.red, style: StrokeStyle(lineWidth: 2.5, dash: [7, 5]))
                        .allowsHitTesting(false)
                    }

                    // Capture touch input only when Ruler Tap or 2D Cut mode is active
                    if capture.isRulerTapMode || capture.is2DCutMode {
                        Color.clear
                            .contentShape(Rectangle())
                            .gesture(
                                DragGesture(minimumDistance: 0)
                                    .onChanged { value in
                                        if capture.is2DCutMode {
                                            if activeCutDragStart == nil {
                                                activeCutDragStart = value.startLocation
                                            }
                                            activeCutDragEnd = value.location
                                        }
                                    }
                                    .onEnded { value in
                                        let w = max(1, geo.size.width)
                                        let h = max(1, geo.size.height)
                                        if capture.isRulerTapMode {
                                            let norm = CGPoint(x: value.location.x / w, y: value.location.y / h)
                                            capture.handleRulerScreenTap(normalizedPoint: norm)
                                        } else if capture.is2DCutMode, let s = activeCutDragStart {
                                            let sNorm = CGPoint(x: s.x / w, y: s.y / h)
                                            let eNorm = CGPoint(x: value.location.x / w, y: value.location.y / h)
                                            capture.apply2DScreenCutLine(startNormalized: sNorm, endNormalized: eNorm)
                                            activeCutDragStart = nil
                                            activeCutDragEnd = nil
                                        }
                                    }
                            )
                    }
                }
            }
            .ignoresSafeArea()

            VStack(spacing: 6) {
                topHUD
                if capture.cameraAuthState == .denied {
                    deniedPermissionBanner
                }
                if let banner = capture.convergenceBanner {
                    Text(banner)
                        .font(.caption.monospaced().bold())
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.green.opacity(0.85), in: Capsule())
                        .foregroundStyle(.black)
                }
                Spacer()
                overlayLegendStrip
                bottomControlDeck
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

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
        .sheet(isPresented: $showAddRefSheet) {
            addEverydayReferenceSheet
        }
        .sheet(isPresented: $showAddToolSheet) {
            addCustomCalibrationToolSheet
        }
        .task {
            let profile = await capture.requestCameraPermissionAndStart()
            capabilityProfile = profile
        }
    }

    // MARK: - Top HUD & Legend

    private var topHUD: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(capture.isSimulatorDemoMode ? "RoomTwin S1 · Sim Demo" : "RoomTwin S1")
                        .font(.subheadline.bold()).foregroundStyle(.white)
                    Text(
                        String(
                            format: "%.0f FPS · Sharp %.0f/100 · KF %d · Views %d",
                            capture.fps, capture.roiSharpness, capture.capturedCount,
                            capture.activePrimitive?.distinctViewBins ?? 0)
                    )
                    .font(.caption2.monospaced()).foregroundStyle(roiBorderColor)
                }
                Spacer()
                if !capture.isSimulatorDemoMode {
                    Button(capture.isRunning ? "Pause" : "Start") {
                        if capture.isRunning {
                            capture.stopSession()
                        } else {
                            capture.startSession(with: capabilityProfile)
                        }
                    }
                    .disabled(isCapturingRAW)
                    .font(.caption.bold())
                    .buttonStyle(.borderedProminent)
                    .tint(capture.isRunning ? .orange : .green)
                }
            }

            if let prim = capture.activePrimitive, prim.initialized {
                HStack(spacing: 6) {
                    Text(
                        String(
                            format: "W %.0f±%.0f · H %.0f±%.0f · D %.0f±%.0f mm",
                            prim.widthMeters * 1000, prim.widthStdMeters * 1000,
                            prim.heightMeters * 1000, prim.heightStdMeters * 1000,
                            prim.depthMeters * 1000, prim.depthStdMeters * 1000)
                    )
                    .font(.caption2.monospaced().bold())
                    .foregroundStyle(.white)
                    Spacer()
                    if prim.hasUnboundedUnknownFace {
                        Text("UNKNOWN")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .background(.purple, in: Capsule())
                            .foregroundStyle(.white)
                    }
                }
            }

            if capture.autoCaptureEnabled {
                HStack(spacing: 6) {
                    ProgressView(value: capture.autoCaptureProgress)
                        .tint(capture.autoCapturePhase == .stabilising ? .green : .cyan)
                        .frame(width: 64)
                    Text(capture.autoCaptureGuidance)
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.9))
                        .lineLimit(1)
                }
            } else {
                Text(capture.lastStatusMessage)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1)
            }
        }
        .padding(9)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private var overlayLegendStrip: some View {
        HStack(spacing: 10) {
            legendChip("Measured", color: .green)
            legendChip("Ruler", color: .cyan)
            legendChip("Inferred ▤", color: .orange)
            legendChip("Unknown", color: .purple)
            legendChip("±2σ Shell", color: .mint)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.black.opacity(0.45), in: Capsule())
    }

    private func legendChip(_ title: String, color: Color) -> some View {
        HStack(spacing: 3) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(title).font(.system(size: 9, weight: .medium)).foregroundStyle(.white)
        }
    }

    private var deniedPermissionBanner: some View {
        HStack {
            Text("Camera permission denied. Enable Camera access in Settings.")
                .font(.caption).foregroundStyle(.white)
            Spacer()
            Button("Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            .buttonStyle(.borderedProminent).tint(.red)
        }
        .padding(8)
        .background(.red.opacity(0.75), in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Bottom S1 Control Deck

    private var bottomControlDeck: some View {
        VStack(spacing: 8) {
            Picker("Tab", selection: $selectedTab) {
                ForEach(S1Tab.allCases, id: \.self) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)

            switch selectedTab {
            case .scan:
                scanControls
            case .ruler:
                rulerControls
            case .edit:
                editControls
            case .library:
                libraryControls
            case .fit:
                fitControls
            case .tools:
                toolsControls
            }
        }
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func activeCutDragLine(in size: CGSize) -> (CGPoint, CGPoint)? {
        if let s = activeCutDragStart, let e = activeCutDragEnd {
            return (s, e)
        }
        if let committed = capture.cutLineNormalized {
            return (
                CGPoint(x: committed.0.x * size.width, y: committed.0.y * size.height),
                CGPoint(x: committed.1.x * size.width, y: committed.1.y * size.height)
            )
        }
        return nil
    }

    // MARK: - Tab 2: Ruler & Stationery Calibration (Scale Provenance + Thickness Offset)

    private var rulerControls: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Picker("Tool", selection: $capture.selectedToolId) {
                    ForEach(capture.calibrationTools) { tool in
                        Text(String(format: "%@ (%.0fmm)", tool.name, tool.measuredLengthMeters * 1000.0))
                            .tag(tool.id)
                    }
                }
                .pickerStyle(.menu)
                Spacer()
                Button("+ Custom") { showAddToolSheet = true }
                    .font(.caption2).buttonStyle(.bordered)
            }

            if let tool = capture.selectedCalibrationTool {
                Text(
                    String(
                        format: "Spec: %.1fmm · Thick %.1fmm · Tol ±%.1fmm%@",
                        tool.measuredLengthMeters * 1000.0,
                        tool.thicknessOffsetMeters * 1000.0,
                        tool.toleranceMeters * 1000.0,
                        tool.parentScaleToolId != nil ? " · Linked Provenance" : ""
                    )
                )
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                Toggle("Tap 2 Ends", isOn: $capture.isRulerTapMode)
                    .font(.caption2)
                    .onChange(of: capture.isRulerTapMode) { _, active in
                        if active { capture.is2DCutMode = false }
                    }

                Button("Clear") { capture.clearRulerMeasurement() }
                    .font(.caption2).buttonStyle(.bordered)

                Button("Apply Scale") { capture.applyLatestRulerCalibration() }
                    .font(.caption2)
                    .buttonStyle(.borderedProminent)
                    .disabled(capture.latestRulerSolution == nil)
            }

            if let sol = capture.latestRulerSolution {
                Text(
                    String(
                        format: "3D Span %.1fmm → True %.1fmm · Scale ×%.4f (%+.1f%%, ±%.2f%%)",
                        sol.thicknessCompensatedMeters * 1000.0,
                        sol.trueLengthMeters * 1000.0,
                        sol.scaleFactor,
                        sol.relativeErrorPercent,
                        sol.relativeScaleStd * 100.0
                    )
                )
                .font(.caption2.monospaced())
                .foregroundStyle(.yellow)
                .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Place a ruler, set square, A4 sheet, or card on the object, toggle 'Tap 2 Ends', and tap points A & B on screen.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Tab 1: Live Scan & Auto-Capture

    private var scanControls: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Button(capture.isSimulatorDemoMode ? "Sim Angle" : "Capture & Fuse") {
                    capture.captureKeyframe(isAuto: false)
                }
                .disabled(isCapturingRAW)
                .buttonStyle(.borderedProminent)

                Button("Reset Obj") {
                    capture.resetActiveObject()
                }
                .buttonStyle(.bordered)

                Button("Place Box") {
                    capture.placeTargetInFrontOfCamera()
                }
                .buttonStyle(.bordered)

                Button("Epoch") {
                    capture.bumpPlacementEpoch()
                }
                .buttonStyle(.bordered)
            }
            .font(.caption)

            HStack {
                Toggle("Auto-Capture", isOn: $capture.autoCaptureEnabled)
                    .font(.caption)
                Spacer(minLength: 12)
                Toggle("Gravity Fix", isOn: $capture.gravityCorrectionMode)
                    .font(.caption)
            }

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
                        .font(.caption2)
                }
            }
        }
    }

    // MARK: - Tab 2: Unknown Face Hypothesis, 3D Trim & Ruler Override

    private var editControls: some View {
        let faceState = capture.activePrimitive?.faces.first { $0.face == selectedFace }
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Picker("Face", selection: $selectedFace) {
                    ForEach(PrimitiveFace.allCases, id: \.self) { f in
                        Text(f.displayName).tag(f)
                    }
                }
                .pickerStyle(.menu)
                Spacer()
                if let faceState {
                    Text("\(faceState.observability.rawValue) · σ=\(String(format: "%.1f", faceState.stdDevMeters * 1000))mm")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            // Hypothesis quick actions for unobserved / inferred surfaces
            HStack(spacing: 6) {
                Button("Flat") {
                    capture.setFaceHypothesis(selectedFace, hypothesis: .flatDefault)
                }.buttonStyle(.bordered)
                Button("Recess") {
                    capture.setFaceHypothesis(selectedFace, hypothesis: .recessed, offsetMM: hypothesisOffsetMM)
                }.buttonStyle(.bordered)
                Button("Protrude") {
                    capture.setFaceHypothesis(selectedFace, hypothesis: .protruding, offsetMM: hypothesisOffsetMM)
                }.buttonStyle(.bordered)
                Button("Unknown") {
                    capture.setFaceHypothesis(selectedFace, hypothesis: .unboundedUnknown)
                }.buttonStyle(.bordered).tint(.purple)
            }
            .font(.caption2)

            HStack {
                Text(String(format: "Offset %.0fmm", hypothesisOffsetMM)).font(.caption2.monospaced())
                Slider(value: $hypothesisOffsetMM, in: 5...100, step: 5)
                Button("-10mm") { capture.trimFace(selectedFace, deltaMM: -10) }
                    .font(.caption2).buttonStyle(.bordered)
                Button("+10mm") { capture.trimFace(selectedFace, deltaMM: 10) }
                    .font(.caption2).buttonStyle(.bordered)
            }

            // Dual segmentation (2D Cut Line vs 3D Face Trim) + 4-DoF Relocalization + Side-Profile Flatness
            HStack(spacing: 6) {
                Toggle("2D Cut", isOn: $capture.is2DCutMode)
                    .font(.caption2)
                    .onChange(of: capture.is2DCutMode) { _, active in
                        if active { capture.isRulerTapMode = false }
                    }
                if capture.cutLineNormalized != nil {
                    Button("Clear Cut") { capture.clear2DCutLine() }
                        .font(.caption2).buttonStyle(.bordered)
                }
                Toggle("4-DoF Align", isOn: $capture.is4DoFAlignMode)
                    .font(.caption2)
                Button("Flatness") {
                    capture.runSideProfileFlatnessCheck(face: selectedFace)
                }
                .font(.caption2).buttonStyle(.bordered).tint(.pink)
            }

            if capture.is4DoFAlignMode {
                HStack(spacing: 4) {
                    Button("←X") { capture.shift4DoF(dxMM: -20) }
                    Button("X→") { capture.shift4DoF(dxMM: 20) }
                    Button("↑Z") { capture.shift4DoF(dzMM: -20) }
                    Button("Z↓") { capture.shift4DoF(dzMM: 20) }
                    Button("↺5°") { capture.shift4DoF(dYawDeg: 5) }
                    Button("↻5°") { capture.shift4DoF(dYawDeg: -5) }
                    Button("Snap") { capture.snapRefineAfterRelocalize() }
                        .buttonStyle(.borderedProminent)
                }
                .font(.caption2)
                .buttonStyle(.bordered)
            }

            if let flat = capture.latestFlatnessResult, capture.sideProfileCheckFace == selectedFace {
                Text(
                    String(
                        format: "Side Profile (%d pts): Bump +%.1fmm · Recess -%.1fmm · RMS %.1fmm%@",
                        flat.sampleCount,
                        flat.maxProtrusionMeters * 1000.0,
                        flat.maxRecessMeters * 1000.0,
                        flat.rmsMeters * 1000.0,
                        flat.hasSignificantBump ? " [NON-FLAT]" : " [FLAT]"
                    )
                )
                .font(.caption2.monospaced())
                .foregroundStyle(flat.hasSignificantBump ? .pink : .green)
            }

            // Quick manual ruler / tape measurement injection
            HStack(spacing: 6) {
                Picker("Axis", selection: $rulerAxis) {
                    Text("W").tag(0)
                    Text("H").tag(1)
                    Text("D").tag(2)
                }
                .pickerStyle(.segmented)
                .frame(width: 96)

                TextField("mm", text: $rulerInputMM)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.decimalPad)
                    .font(.caption.monospaced())
                    .frame(width: 72)

                Button("Apply Ruler (±1mm)") {
                    if let val = Double(rulerInputMM), val >= 20 {
                        capture.applyManualDimension(axis: rulerAxis, measuredMM: val, stdMM: 1.0)
                    }
                }
                .font(.caption2)
                .buttonStyle(.borderedProminent)
            }
        }
    }

    // MARK: - Tab 3: Lightweight Personal Single-Object Library

    private var libraryControls: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                TextField("Object name (e.g. Side Cabinet)", text: $newAssetName)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
                Picker("Rigidity", selection: $newAssetRigidity) {
                    Text("Static").tag(ObjectRigidity.static)
                    Text("Movable").tag(ObjectRigidity.articulated)
                    Text("Soft").tag(ObjectRigidity.soft)
                }
                .pickerStyle(.menu)
            }

            HStack(spacing: 8) {
                Toggle("Ref Item", isOn: $newAssetIsReference)
                    .font(.caption2)
                    .frame(width: 95)
                Button("Save Scanned") {
                    capture.saveActiveObjectToLibrary(
                        name: newAssetName,
                        rigidity: newAssetRigidity,
                        isReference: newAssetIsReference
                    )
                    newAssetName = ""
                }
                .font(.caption2)
                .buttonStyle(.borderedProminent)

                Button("+ Manual Ref") {
                    showAddRefSheet = true
                }
                .font(.caption2)
                .buttonStyle(.bordered)
            }

            if capture.libraryAssets.isEmpty {
                Text("No saved objects yet — save the live scanned object or add an everyday reference item.")
                    .font(.caption2).foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(capture.libraryAssets) { item in
                            HStack {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("\(item.name)\(item.isReferenceItem ? " [Ref]" : "") · \(item.rigidity.rawValue)")
                                        .font(.caption2.bold())
                                    Text(
                                        String(
                                            format: "%.0f×%.0f×%.0f mm (±%.1fmm)",
                                            item.primitive.widthMeters * 1000,
                                            item.primitive.heightMeters * 1000,
                                            item.primitive.depthMeters * 1000,
                                            item.primitive.widthStdMeters * 1000)
                                    )
                                    .font(.caption2.monospaced()).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Fit") {
                                    capture.selectedAssetForFitId = item.id
                                    capture.showVirtualSlotOverlay = true
                                    selectedTab = .fit
                                }
                                .font(.caption2).buttonStyle(.bordered)
                                Button(role: .destructive) {
                                    capture.deleteLibraryAsset(id: item.id)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .font(.caption2).buttonStyle(.borderless)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
                .frame(maxHeight: 110)
            }
        }
    }

    // MARK: - Tab 4: 4-State Virtual Slot Fit

    private var fitControls: some View {
        let eval = capture.currentFitEvaluation()
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Toggle("3D Slot Overlay", isOn: $capture.showVirtualSlotOverlay)
                    .font(.caption)
                Spacer()
                if capture.selectedAssetForFitId != nil {
                    Button("Use Live Obj") { capture.selectedAssetForFitId = nil }
                        .font(.caption2).buttonStyle(.bordered)
                }
            }

            HStack {
                Text(String(format: "Slot %.0f±%.0fmm", capture.slotWidthMM, capture.slotStdMM))
                    .font(.caption2.monospaced())
                Slider(value: $capture.slotWidthMM, in: 200...1400, step: 5)
            }

            HStack {
                Text(String(format: "Margin %.0fmm", capture.requiredMarginMM))
                    .font(.caption2.monospaced())
                Slider(value: $capture.requiredMarginMM, in: 0...25, step: 1)
                Toggle("Shared Scale", isOn: $capture.sharedScaleCorrelation)
                    .font(.caption2)
                    .frame(width: 115)
            }

            if let eval {
                let d = eval.result.decision
                let verdictColor: Color = (d == .pass ? .green : (d == .fail ? .red : (d == .blockedByUnknown ? .purple : .orange)))
                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        String(
                            format: "%@ (%.0f±%.1fmm) → %@",
                            eval.targetName, eval.objectWidthMM, eval.objectStdMM, d.rawValue.uppercased())
                    )
                    .font(.caption.monospaced().bold())
                    .foregroundStyle(verdictColor)
                    if d == .blockedByUnknown {
                        Text("Blocked: an unobserved face is marked Unknown. Edit hypothesis or scan the hidden face.")
                            .font(.caption2).foregroundStyle(.purple)
                    } else {
                        let suggestTarget =
                            eval.result.dominantVarianceShareSlot >= 0.5
                            ? "Remeasure slot width" : "Capture wider baseline or ruler-measure object"
                        Text(
                            String(
                                format: "Clearance %.1fmm (±%.1fmm) · P(fit)=%.1f%% %@",
                                eval.result.expectedClearanceMeters * 1000,
                                eval.result.clearanceStdDevMeters * 1000,
                                eval.result.passProbability * 100,
                                d == .marginalNeedsRemeasure ? "· Tip: \(suggestTarget)" : "")
                        )
                        .font(.caption2.monospaced())
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else {
                Text("Scan an object or pick one from Library to evaluate 4-state fit.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Tab 5: S0 Hardware Probes & SSD Export Tools

    private var toolsControls: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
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

                Button("OLED") { runShortOLEDSequence() }
                    .buttonStyle(.bordered)
            }
            .font(.caption2)

            HStack(spacing: 6) {
                Button("SSD: \(storage.authorizedDirectoryName)") { storage.isPickerPresented = true }
                    .buttonStyle(.bordered)
                    .lineLimit(1)
                Button("Bench") { storage.runWriteReadBenchmark(megabytes: 32) }
                    .buttonStyle(.bordered).disabled(storage.isBusy)
                Button("Sync") {
                    storage.syncBundleToExternal(capture.ensureBundleCommitted())
                }.buttonStyle(.borderedProminent).disabled(storage.isBusy)
                Button("JSON") {
                    if let url = capture.exportReadableReportJSON() { shareURL = url }
                }.buttonStyle(.bordered)
                Button("Verify") { capture.commitAndVerifyCurrentBundle() }
                    .buttonStyle(.bordered)
            }
            .font(.caption2)

            Text(probeLog).font(.caption2.monospaced()).fixedSize(horizontal: false, vertical: true)
            Text("SSD: \(storage.lastSyncResult)").font(.caption2.monospaced()).fixedSize(horizontal: false, vertical: true)
            if let v = capture.latestVerificationSummary {
                Text("Verify: \(v)").font(.caption2.monospaced()).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Sheets & Overlays

    private var addEverydayReferenceSheet: some View {
        NavigationStack {
            Form {
                Section("Everyday Item on Hand") {
                    TextField("Name (e.g. MacBook 14, A4 Paper, Box)", text: $refName)
                    TextField("Width (mm)", text: $refW).keyboardType(.decimalPad)
                    TextField("Height (mm)", text: $refH).keyboardType(.decimalPad)
                    TextField("Depth (mm)", text: $refD).keyboardType(.decimalPad)
                }
            }
            .navigationTitle("Add Personal Reference")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showAddRefSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        capture.addManualReferenceToLibrary(
                            name: refName,
                            widthMM: Double(refW) ?? 300,
                            heightMM: Double(refH) ?? 200,
                            depthMM: Double(refD) ?? 150
                        )
                        showAddRefSheet = false
                    }
                }
            }
        }
    }

    private var addCustomCalibrationToolSheet: some View {
        NavigationStack {
            Form {
                Section("Physical Ruler / Stationery Spec") {
                    TextField("Name (e.g. Steel Ruler 30cm)", text: $customToolName)
                    Picker("Type", selection: $customToolKind) {
                        ForEach(CalibrationToolKind.allCases, id: \.self) { k in
                            Text(k.displayName).tag(k)
                        }
                    }
                    TextField("Measured Length (mm)", text: $customToolLengthMM).keyboardType(.decimalPad)
                    TextField("Thickness Offset (mm)", text: $customToolThicknessMM).keyboardType(.decimalPad)
                    TextField("Tolerance ± (mm)", text: $customToolToleranceMM).keyboardType(.decimalPad)
                }
                Section("Scale Provenance (Optional)") {
                    Picker("Calibrated By", selection: $customToolParentId) {
                        Text("Independent Master").tag("")
                        ForEach(capture.calibrationTools) { t in
                            Text(t.name).tag(t.id)
                        }
                    }
                }
            }
            .navigationTitle("Register Calibration Tool")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showAddToolSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        capture.registerCustomCalibrationTool(
                            name: customToolName,
                            kind: customToolKind,
                            measuredLengthMM: Double(customToolLengthMM) ?? 300,
                            thicknessMM: Double(customToolThicknessMM) ?? 1.0,
                            toleranceMM: Double(customToolToleranceMM) ?? 0.5,
                            parentToolId: customToolParentId.isEmpty ? nil : customToolParentId
                        )
                        showAddToolSheet = false
                    }
                }
            }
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
