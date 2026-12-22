import RoomTwinCore
import SwiftUI

enum RefineSubTool: String, CaseIterable {
    case faces = "补拍 / 未知面"
    case ruler = "尺子校准"
    case tune = "微调 / 平整度"
}

enum DrawerSection: String, CaseIterable {
    case library = "物体库"
    case room = "房间排布"
    case fit = "试放"
    case probes = "探针"
    case storage = "SSD"
}

public struct ContentView: View {
    @StateObject private var capture = ARKitCaptureController()
    @StateObject private var storage = ExternalStorageManager()

    @State private var refineSubTool: RefineSubTool = .faces
    @State private var showToolsDrawer: Bool = false
    @State private var drawerSection: DrawerSection = .library

    @State private var capabilityProfile: DeviceCapabilityProfile?
    @State private var probeLog: String = "iPhone 16 Pro 硬件与光学探针就绪"
    @State private var showOLEDFlashPattern = false
    @State private var oledColorIndex = 0
    @State private var isCapturingRAW = false
    @State private var shareURL: URL?

    // Ruler & Stationery calibration state
    @State private var showAddToolSheet: Bool = false
    @State private var customToolName: String = "我的钢尺"
    @State private var customToolKind: CalibrationToolKind = .steelRuler
    @State private var customToolLengthMM: String = "300"
    @State private var customToolThicknessMM: String = "1.0"
    @State private var customToolToleranceMM: String = "0.5"
    @State private var customToolParentId: String = ""
    @State private var activeCutDragStart: CGPoint?
    @State private var activeCutDragEnd: CGPoint?

    // Edit & face hypothesis state
    @State private var selectedFace: PrimitiveFace = .backNegZ
    @State private var hypothesisOffsetMM: Double = 25.0
    @State private var rulerAxis: Int = 0
    @State private var rulerInputMM: String = "600"

    // Manual everyday reference sheet
    @State private var showAddRefSheet: Bool = false
    @State private var refName: String = "日常参考物"
    @State private var refW: String = "300"
    @State private var refH: String = "200"
    @State private var refD: String = "150"

    private let opticalProbe = PrecisionOpticalProbe()
    private let oledColors: [Color] = [.black, .red, .green, .blue, .white]

    public init() {}

    public var body: some View {
        ZStack {
            // Pure Metal zero-copy camera + hardware depth-occluded real surface growth & multi-shape wireframe
            MetalCameraView(captureController: capture)
                .ignoresSafeArea()

            // Center Measure-style aim reticle + touch layer for Ruler 2-point taps & 2D Cut drag
            GeometryReader { geo in
                ZStack {
                    if capture.appScanMode == .fullRoom
                        || (capture.appScanMode == .arPlacement && !capture.isPlacementAnchored)
                        || (capture.appScanMode == .singleObject
                            && (capture.workflowStage == .scanAndSelect || capture.isBrushPaintingActive))
                    {
                        centerReticleHUD
                            .position(x: geo.size.width * 0.5, y: geo.size.height * 0.5 - 12)
                            .allowsHitTesting(false)
                    }

                    // 2D Ruler tap pins
                    ForEach(Array(capture.rulerTapScreenPoints.enumerated()), id: \.offset) { idx, normPt in
                        Circle()
                            .fill(Color.yellow)
                            .frame(width: 16, height: 16)
                            .overlay(
                                Text(idx == 0 ? "A" : "B")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.black)
                            )
                            .position(x: normPt.x * geo.size.width, y: normPt.y * geo.size.height)
                            .allowsHitTesting(false)
                    }

                    // 2D Cut line visualization
                    if let line = activeCutDragLine(in: geo.size) {
                        Path { p in
                            p.move(to: line.0)
                            p.addLine(to: line.1)
                        }
                        .stroke(Color.red, style: StrokeStyle(lineWidth: 2.5, dash: [7, 5]))
                        .allowsHitTesting(false)
                    }

                    // Native multi-touch gesture layer for AR Placement (1-finger drag position/Y/tilt + 2-finger rotate & scale!)
                    if capture.appScanMode == .arPlacement {
                        ARPlacementGestureOverlay(
                            onPan: { dx, dy in
                                capture.handleARPlacementPan(dxPoints: dx, dyPoints: dy)
                            },
                            onTwist: { rad in
                                capture.handleARPlacementTwist(deltaRadians: rad)
                            },
                            onPinch: { scaleDelta in
                                capture.handleARPlacementPinch(scaleDelta: scaleDelta)
                            }
                        )
                    }

                    // Intercept screen touches only when Ruler Tap or 2D Cut mode is toggled on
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
                                            capture.handleRulerScreenTap(
                                                normalizedPoint: CGPoint(x: value.location.x / w, y: value.location.y / h))
                                        } else if capture.is2DCutMode, let s = activeCutDragStart {
                                            capture.apply2DScreenCutLine(
                                                startNormalized: CGPoint(x: s.x / w, y: s.y / h),
                                                endNormalized: CGPoint(x: value.location.x / w, y: value.location.y / h)
                                            )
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
                topGuidedHUD
                if capture.cameraAuthState == .denied {
                    deniedPermissionBanner
                }
                if let banner = capture.convergenceBanner {
                    Text(banner)
                        .font(.caption.monospaced().bold())
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.green.opacity(0.88), in: Capsule())
                        .foregroundStyle(.black)
                }
                if let change = capture.pendingChangeEvent {
                    changeDetectionBanner(change)
                }
                if capture.isTier2CornerPickMode {
                    tier2RelocalizationBar
                }
                if capture.appScanMode == .arPlacement && capture.suspendedReviewSnapshot != nil {
                    Button {
                        capture.returnToVirtualPreviewFromARPlacement()
                    } label: {
                        Label("切回虚拟 3D 预览空间", systemImage: "cube.fill")
                            .font(.caption.bold())
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.indigo.opacity(0.90), in: Capsule())
                            .foregroundStyle(.white)
                    }
                }
                if let retakeFace = capture.faceRetakeTarget {
                    faceRetakeBanner(retakeFace)
                }
                if capture.appScanMode == .fullRoom, let unobs = capture.firstUnobservedHeightOpening {
                    openingLookUpGuidanceBanner(unobs)
                }
                Spacer()
                if capture.appScanMode == .singleObject && capture.hasValidSelection {
                    plannerRecommendationPill
                }
                bottomGuidedWizardDeck
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            if showOLEDFlashPattern {
                oledPatternOverlay
            }
        }
        // Step 3: Clean Full-Screen 3-Axis 3D Model Viewer
        .fullScreenCover(
            item: $capture.completedSnapshot,
            onDismiss: {
                if capture.workflowStage == .completed {
                    capture.workflowStage = .refine
                }
            }
        ) { snap in
            CompletedObjectReviewSheet(
                snapshot: snap,
                capture: capture,
                onDismissToRefine: {
                    capture.completedSnapshot = nil
                    capture.workflowStage = .refine
                },
                onStartNextObject: {
                    capture.resetActiveObject()
                }
            )
        }
        // Top-right Tools & Library Drawer Sheet (secondary sheets triggered from inside the drawer
        // are attached directly to the drawer content so SwiftUI presents them cleanly over the drawer)
        .sheet(isPresented: $showToolsDrawer) {
            toolsAndLibraryDrawer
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
        }
        .sheet(isPresented: $showAddToolSheet) {
            addCustomCalibrationToolSheet
        }
        .task {
            let profile = await capture.requestCameraPermissionAndStart()
            capabilityProfile = profile
        }
    }

    // MARK: - S2 Active Experiment Planner Pill, Change Isolation Banner & Tier 2 Alignment Bar

    private var plannerRecommendationPill: some View {
        let rec = capture.currentPlannerRecommendation()
        return Button {
            switch rec.kind {
            case .confirmWallFlushOrBackFace:
                if let f = rec.targetFace { selectedFace = f }
                refineSubTool = .faces
                if capture.workflowStage == .scanAndSelect { capture.proceedToRefineStep() }
            case .applyRulerOrCardScale:
                refineSubTool = .ruler
                if capture.workflowStage == .scanAndSelect { capture.proceedToRefineStep() }
            case .enterManualDimension:
                if let ax = rec.targetAxis { rulerAxis = ax }
                refineSubTool = .tune
                if capture.workflowStage == .scanAndSelect { capture.proceedToRefineStep() }
            case .readyToComplete:
                capture.completeCurrentObject()
            case .captureAdditionalViewpoint, .inspectDoorSwingClearance:
                break
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: rec.kind == .readyToComplete ? "checkmark.seal.fill" : "lightbulb.fill")
                    .foregroundStyle(rec.kind == .readyToComplete ? .green : .yellow)
                Text(rec.title)
                    .font(.caption2.bold())
                    .lineLimit(1)
                    .foregroundStyle(.white)
                Spacer(minLength: 4)
                if rec.kind != .captureAdditionalViewpoint {
                    Text("去处理 ›")
                        .font(.caption2.bold())
                        .foregroundStyle(.cyan)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.black.opacity(0.68), in: Capsule())
        }
    }

    private func changeDetectionBanner(_ event: ChangeDetectionEvent) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(
                String(
                    format: "检测到「%@」位姿变化（位移 %.0fmm / 偏转 %.0f°）",
                    event.instanceName,
                    event.translationResidualMeters * 1000.0,
                    event.yawResidualDegrees
                )
            )
            .font(.caption.bold())
            .foregroundStyle(.white)
            Text("确认属性以保护静态刚性重定位锚点池：")
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.8))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 6)], spacing: 6) {
                ForEach(ChangeResolutionChoice.allCases, id: \.self) { choice in
                    Button(choice.displayName) {
                        capture.resolvePendingChange(choice)
                    }
                    .font(.caption2.bold())
                    .frame(maxWidth: .infinity)
                    .buttonStyle(.borderedProminent)
                    .tint(choice == event.suggestedChoice ? .orange : (choice == .addAsSeparateObject ? .blue : .gray))
                }
            }
        }
        .padding(10)
        .background(Color.black.opacity(0.84), in: RoundedRectangle(cornerRadius: 12))
    }

    private var tier2RelocalizationBar: some View {
        HStack(spacing: 8) {
            Text("Tier 2 对齐：已选 \(capture.tier2PickedARCorners.count)/2 个刚性角点")
                .font(.caption.bold())
                .foregroundStyle(.white)
            Spacer()
            Button("标记此角点") {
                capture.pickTier2CornerAtReticle()
            }
            .font(.caption.bold())
            .buttonStyle(.borderedProminent)
            .tint(.cyan)
            Button("取消") {
                capture.isTier2CornerPickMode = false
            }
            .font(.caption)
            .buttonStyle(.bordered)
        }
        .padding(10)
        .background(Color.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 12))
    }

    private func faceRetakeBanner(_ face: PrimitiveFace) -> some View {
        VStack(spacing: 8) {
            Text("单面正拍贴图：请将「\(face.displayName)」对准画面中央")
                .font(.caption.bold())
                .foregroundStyle(.white)
            HStack(spacing: 10) {
                Button {
                    capture.captureFaceTextureRetakeNow()
                } label: {
                    Label("拍下并矫正贴到此面", systemImage: "camera.shutter.button.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.cyan)

                Button("取消") {
                    capture.cancelFaceTextureRetake()
                }
                .buttonStyle(.bordered)
                .tint(.white)
            }
            .font(.caption.bold())
        }
        .padding(10)
        .background(Color.black.opacity(0.84), in: RoundedRectangle(cornerRadius: 12))
    }

    private func openingLookUpGuidanceBanner(_ op: RoomOpeningMarker) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.up.circle.fill")
                    .foregroundStyle(.orange)
                Text("抬头扫过「\(op.label)」顶部过梁即可自动锁定真实高度（虚线→绿色）")
                    .font(.caption2.bold())
                    .foregroundStyle(.white)
            }
            HStack(spacing: 6) {
                Text(String(format: "当前 %.2fm", op.heightMeters))
                    .font(.caption2.monospaced())
                    .foregroundStyle(.orange)
                Spacer()
                Button("-5cm") { capture.adjustLatestOpeningHeight(deltaMeters: -0.05, openingId: op.id) }
                Button("+5cm") { capture.adjustLatestOpeningHeight(deltaMeters: 0.05, openingId: op.id) }
                Button(op.kind == .doorway ? "采用 2.05m" : "采用 1.20m") {
                    capture.applyOpeningHeightPreset(meters: op.kind == .doorway ? 2.05 : 1.20, openingId: op.id)
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
            }
            .font(.caption2.bold())
            .buttonStyle(.bordered)
        }
        .padding(10)
        .background(Color.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 12))
    }

    // MARK: - Center Measure-Style Reticle

    private var centerReticleHUD: some View {
        let isPainting = capture.isBrushPaintingActive
        let color: Color =
            isPainting
            ? (capture.isBrushEraserMode ? .red : .green)
            : (capture.surfaceReticle?.isSnappedToPlane == true ? .yellow : .white.opacity(0.88))

        return VStack(spacing: 5) {
            if let dist = capture.reticleDistanceMeters {
                Text(String(format: "%.2fm · %@", dist, capture.reticleSurfaceLabel))
                    .font(.caption2.monospaced().bold())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.black.opacity(0.65), in: Capsule())
                    .foregroundStyle(color)
            }
            ZStack {
                Circle()
                    .strokeBorder(color, lineWidth: isPainting ? 3 : 2)
                    .frame(width: isPainting ? 44 : 34, height: isPainting ? 44 : 34)
                Circle()
                    .fill(color)
                    .frame(width: 6, height: 6)
            }
        }
    }

    // MARK: - Clean Top Guided HUD

    private var topGuidedHUD: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Top-level 3-mode switcher: Single Object Scan | Full-Room Scan | Interactive AR Placement
            Picker("工作模式", selection: $capture.appScanMode) {
                ForEach(AppScanMode.allCases, id: \.self) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.segmented)

            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(topModeHeadline)
                        .font(.subheadline.bold())
                        .foregroundStyle(.white)
                    Text(topModeReadout)
                        .font(.caption2.monospaced().bold())
                        .foregroundStyle(topModeReadoutColor)
                        .lineLimit(1)
                }

                Spacer()

                if capture.appScanMode == .singleObject && capture.hasValidSelection {
                    Button(
                        capture.hiddenLineMode == .hidden ? "仅可见" : (capture.hiddenLineMode == .dashed ? "虚线" : "透视")
                    ) {
                        capture.cycleHiddenLineMode()
                    }
                    .font(.caption2.bold())
                    .buttonStyle(.bordered)
                    .tint(.cyan)
                }

                Button {
                    capture.toggleScanningTorch()
                } label: {
                    Image(systemName: capture.isTorchEnabled ? "flashlight.on.fill" : "flashlight.off.fill")
                }
                .disabled(isCapturingRAW)
                .accessibilityLabel("开关扫描补光灯")
                .font(.caption.bold())
                .buttonStyle(.borderedProminent)
                .tint(capture.isTorchEnabled ? .yellow : .gray.opacity(0.65))

                Button {
                    if capture.appScanMode == .fullRoom {
                        capture.clearRoomOpenings()
                    } else if capture.appScanMode == .arPlacement {
                        capture.isPlacementAnchored = false
                    } else {
                        capture.resetActiveObject()
                    }
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                }
                .accessibilityLabel("重置当前状态")
                .font(.caption.bold())
                .buttonStyle(.borderedProminent)
                .tint(.red)

                Button {
                    showToolsDrawer = true
                } label: {
                    Image(systemName: "line.3.horizontal")
                }
                .accessibilityLabel("物体库与工具抽屉")
                .font(.caption.bold())
                .buttonStyle(.bordered)
                .tint(.white)
            }

            // Compact live guidance status line
            HStack(spacing: 6) {
                if capture.appScanMode == .singleObject && capture.workflowStage == .refine && capture.autoCaptureEnabled {
                    ProgressView(value: capture.autoCaptureProgress)
                        .tint(capture.autoCapturePhase == .stabilising ? .green : .cyan)
                        .frame(width: 48)
                }
                Text(capture.lastStatusMessage.isEmpty ? capture.autoCaptureGuidance : capture.lastStatusMessage)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.88))
                    .lineLimit(1)
                Spacer()
            }
        }
        .padding(9)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private var topModeHeadline: String {
        switch capture.appScanMode {
        case .singleObject:
            return capture.workflowStage.stepTitle
        case .fullRoom:
            return "全屋房壳扫描（原地慢转扫四周墙面）"
        case .arPlacement:
            return "AR 实尺试放 · \(capture.placementTargetName)"
        }
    }

    private var topModeReadout: String {
        switch capture.appScanMode {
        case .singleObject:
            if let shape = capture.activeShape, shape.initialized {
                return shape.summaryReadoutMM
            }
            return capture.scannedMeshTriangles > 0
                ? "已扫描表面 \(capture.scannedMeshTriangles) 面 · \(Int(capture.fps)) FPS"
                : "移动手机扫出真实表面 · \(Int(capture.fps)) FPS"
        case .fullRoom:
            if let shell = capture.liveRoomShellPreview {
                return String(
                    format: "估计房壳 %.2fm × %.2fm × 高 %.2fm · 开口 %d",
                    shell.widthMeters, shell.depthMeters, shell.heightMeters, capture.markedRoomOpenings.count
                )
            }
            return "已扫网格 \(capture.scannedMeshTriangles) 面 · 请继续慢转扫墙体"
        case .arPlacement:
            return String(
                format: "%.0f×%.0f×%.0fmm · %@",
                capture.placementWidthMeters * 1000,
                capture.placementHeightMeters * 1000,
                capture.placementDepthMeters * 1000,
                capture.isPlacementAnchored ? "已固定落位" : "跟随准星移动"
            )
        }
    }

    private var topModeReadoutColor: Color {
        switch capture.appScanMode {
        case .singleObject:
            return (capture.activeShape?.initialized == true) ? .green : .cyan
        case .fullRoom:
            return (capture.liveRoomShellPreview != nil) ? .green : .cyan
        case .arPlacement:
            switch capture.placementCollisionStatus {
            case .pass: return .green
            case .marginalNeedsRemeasure: return .orange
            case .fail: return .red
            case .blockedByUnknown: return .purple
            }
        }
    }

    private var deniedPermissionBanner: some View {
        HStack {
            Text("未获得相机权限，请在设置中开启。")
                .font(.caption).foregroundStyle(.white)
            Spacer()
            Button("去设置") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            .buttonStyle(.borderedProminent).tint(.red)
        }
        .padding(8)
        .background(.red.opacity(0.75), in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Bottom Guided Wizard Deck (Single Object | Full-Room | AR Placement)

    private var bottomGuidedWizardDeck: some View {
        VStack(spacing: 8) {
            switch capture.appScanMode {
            case .singleObject:
                if capture.workflowStage == .scanAndSelect {
                    step1ScanAndSelectDeck
                } else {
                    step2RefineDeck
                }
            case .fullRoom:
                fullRoomScanDeck
            case .arPlacement:
                arPlacementDeck
            }
        }
        .padding(11)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - Full-Room Scanning Guided Deck

    private var fullRoomScanDeck: some View {
        let requiredPts = (capture.roomOpeningMarkMode == .precisionThreePoint) ? 3 : 2
        let pickedPts = capture.pendingOpeningPointsWorld.count
        return VStack(spacing: 7) {
            // Row 1: Room Footprint Style (Orthogonal Manhattan default <-> Raw LiDAR Polygon for curved walls)
            HStack(spacing: 6) {
                Text("轮廓")
                    .font(.caption2.bold())
                    .foregroundStyle(.secondary)
                Picker("轮廓风格", selection: $capture.roomFootprintStyle) {
                    ForEach(RoomFootprintStyle.allCases, id: \.self) { st in
                        Text(st.displayName).tag(st)
                    }
                }
                .pickerStyle(.segmented)
                Toggle("家具", isOn: $capture.showRoomContextOverlay)
                    .toggleStyle(.button)
                    .font(.caption2)
            }

            // Row 2: Opening Kind (Doorway / Window) + Marking Method (2-Point default | Precision 3-Point | Brush)
            HStack(spacing: 6) {
                Picker("开口类型", selection: $capture.roomOpeningKind) {
                    ForEach(RoomOpeningKind.allCases, id: \.self) { k in
                        Text(k.displayName).tag(k)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 112)

                Picker("标记方式", selection: $capture.roomOpeningMarkMode) {
                    Text("2点框").tag(ScopingMode.twoPoint)
                    Text("精确3点").tag(ScopingMode.precisionThreePoint)
                    Text("涂抹").tag(ScopingMode.brush)
                }
                .pickerStyle(.segmented)
            }

            // Row 3: Primary Opening Mark Trigger (Hold-to-Brush OR Tap Point 1/2/3) + Undo + Confirmed Counter
            HStack(spacing: 8) {
                if capture.roomOpeningMarkMode == .brush {
                    Text(
                        capture.isOpeningBrushActive
                            ? "松手生成\(capture.roomOpeningKind.displayName)框..."
                            : "按住从左到右涂抹\(capture.roomOpeningKind.displayName)"
                    )
                    .font(.subheadline.bold())
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(capture.isOpeningBrushActive ? Color.orange : Color.blue, in: RoundedRectangle(cornerRadius: 10))
                    .foregroundStyle(.white)
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { _ in
                                if !capture.isOpeningBrushActive { capture.beginOpeningBrushStroke() }
                            }
                            .onEnded { _ in
                                capture.endOpeningBrushStroke()
                            }
                    )
                } else {
                    let stepLabel: String = {
                        if pickedPts == 0 { return "标\(capture.roomOpeningKind.displayName)左框 (1/\(requiredPts))" }
                        if pickedPts == 1 { return "标\(capture.roomOpeningKind.displayName)右框 (2/\(requiredPts))" }
                        return "标\(capture.roomOpeningKind.displayName)顶高 (3/3)"
                    }()
                    Button {
                        capture.markOpeningPointAtReticle()
                    } label: {
                        Label(stepLabel, systemImage: capture.roomOpeningKind == .doorway ? "door.left.hand.open" : "window.vertical.open")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 3)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .font(.caption.bold())
                }

                Button {
                    capture.undoLastRoomOpening()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                }
                .buttonStyle(.bordered)
                .disabled(capture.pendingOpeningPointsWorld.isEmpty && capture.markedRoomOpenings.isEmpty)
            }

            // Row 4: Refresh Shell & Commit into 2D Top-Down Floorplan
            HStack(spacing: 8) {
                Button {
                    capture.refreshLiveRoomShellEstimate()
                } label: {
                    Label("刷新轮廓", systemImage: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(.bordered)
                .font(.caption.bold())

                Button {
                    _ = capture.commitFullRoomShell()
                    drawerSection = .room
                    showToolsDrawer = true
                } label: {
                    Label(
                        "保存房壳与 \(capture.markedRoomOpenings.count) 门窗 → 俯视图",
                        systemImage: "checkmark.seal.fill"
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .font(.caption.bold())
            }
        }
    }

    // MARK: - Interactive AR Placement Deck

    private var arPlacementDeck: some View {
        let collisionColor: Color = {
            switch capture.placementCollisionStatus {
            case .pass: return .green
            case .marginalNeedsRemeasure: return .orange
            case .fail: return .red
            case .blockedByUnknown: return .purple
            }
        }()

        return VStack(spacing: 8) {
            // 3 Display Styles: Pure Geometry | Translucent Texture (Default + Collision Border) | Opaque Texture
            Picker("显示风格", selection: $capture.placementDisplayStyle) {
                ForEach(ARPlacementDisplayStyle.allCases, id: \.self) { style in
                    Text(style.displayName).tag(style)
                }
            }
            .pickerStyle(.segmented)

            // Select any saved library object OR instant standard furniture presets
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(capture.libraryAssets) { item in
                        Button(item.name) {
                            capture.startARPlacement(asset: item)
                        }
                        .font(.caption2.bold())
                        .buttonStyle(.borderedProminent)
                        .tint(capture.selectedAssetForFitId == item.id ? .blue : .gray.opacity(0.6))
                    }
                    Button("鞋柜 120×38") {
                        capture.selectPlacementPreset(name: "演示鞋柜", width: 1.20, height: 1.05, depth: 0.38, swing: 0.42)
                    }
                    .font(.caption2)
                    .buttonStyle(.bordered)
                    Button("沙发 200×90") {
                        capture.selectPlacementPreset(name: "双人沙发", width: 2.00, height: 0.85, depth: 0.90)
                    }
                    .font(.caption2)
                    .buttonStyle(.bordered)
                    Button("书桌 140×70") {
                        capture.selectPlacementPreset(name: "书桌", width: 1.40, height: 0.75, depth: 0.70)
                    }
                    .font(.caption2)
                    .buttonStyle(.bordered)
                }
            }

            // Gravity & Architectural Contact Mode Picker (Floor | Floor+Wall | Stack on Support | Wall-Mounted)
            Picker(
                "重力接触",
                selection: Binding(
                    get: { capture.placementContactMode },
                    set: { capture.setPlacementContactMode($0) }
                )
            ) {
                ForEach(PlacementContactMode.allCases, id: \.self) { m in
                    Text(m.displayName).tag(m)
                }
            }
            .pickerStyle(.segmented)

            // Wall-mounted elevation slider (only active when anchored to a vertical wall — never floating in open air!)
            if capture.placementContactMode == .wallMounted {
                HStack(spacing: 8) {
                    Text(String(format: "挂装离地 %.2fm", capture.placementWallMountHeightMeters))
                        .font(.caption2.monospaced().bold())
                        .foregroundStyle(.cyan)
                    Slider(
                        value: Binding(
                            get: { capture.placementWallMountHeightMeters },
                            set: { val in
                                capture.placementWallMountHeightMeters = val
                                capture.applyPlacementGravityAndContact(snapToWallIfApplicable: false)
                                capture.evaluateARPlacementCollision()
                            }
                        ),
                        in: 0.0...2.20,
                        step: 0.05
                    )
                }
            }

            // Live LiDAR Collision + Gravity Support Status
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(capture.placementCollisionMessage)
                        .font(.caption.bold())
                        .foregroundStyle(collisionColor)
                        .lineLimit(1)
                    Text(capture.placementSupportLabel)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.cyan.opacity(0.9))
                        .lineLimit(1)
                }
                Spacer()
                if abs(capture.placementScaleFactor - 1.0) > 0.02
                    || abs(capture.placementPitchRadians) > 0.02
                    || abs(capture.placementRollRadians) > 0.02
                {
                    Button(String(format: "放正/%.0f%%", capture.placementScaleFactor * 100)) {
                        capture.resetPlacementTiltAndScale()
                    }
                    .font(.caption2.bold())
                    .buttonStyle(.bordered)
                    .tint(.yellow)
                }
            }

            // Primary Gravity Floor Reset + Snap Wall + Cycle Wall/Floor Face + Drop + Save
            HStack(spacing: 5) {
                Button {
                    capture.resetPlacementHeightToFloor()
                } label: {
                    Label("贴地", systemImage: "arrow.down.to.line")
                        .padding(.vertical, 3)
                }
                .buttonStyle(.borderedProminent)
                .tint(.cyan)

                Button {
                    capture.cyclePlacementWallFace()
                } label: {
                    Label("贴墙:\(capture.placementWallFace.shortLabel)", systemImage: "rectangle.righthalf.inset.filled")
                        .padding(.vertical, 3)
                }
                .buttonStyle(.borderedProminent)
                .tint(.indigo)

                Button {
                    capture.togglePlacementAnchor()
                } label: {
                    Label(
                        capture.isPlacementAnchored ? "重跟" : "落位",
                        systemImage: capture.isPlacementAnchored ? "scope" : "mappin.and.ellipse"
                    )
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 3)
                }
                .buttonStyle(.borderedProminent)
                .tint(capture.isPlacementAnchored ? .orange : .blue)

                Button {
                    capture.savePlacedFurnitureToDesignLayout()
                } label: {
                    Label("存排布", systemImage: "square.and.arrow.down")
                        .padding(.vertical, 3)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
            }
            .font(.caption2.bold())

            // Floor-face switcher + Direct Touch Mode Toggles + Quick Rotate/Door/Slot
            HStack(spacing: 5) {
                Button(capture.placementFloorFace.displayName) {
                    capture.cyclePlacementFloorFace()
                }
                .tint(.teal)
                if capture.placementContactMode == .wallMounted {
                    Toggle(capture.placementDragVerticalMode ? "拖动:升降Y" : "拖动:水平", isOn: $capture.placementDragVerticalMode)
                        .toggleStyle(.button)
                        .tint(capture.placementDragVerticalMode ? .cyan : .gray)
                        .onChange(of: capture.placementDragVerticalMode) { _, on in
                            if on { capture.placement3AxisRotateMode = false }
                        }
                }
                Toggle("三轴旋转", isOn: $capture.placement3AxisRotateMode)
                    .toggleStyle(.button)
                    .tint(capture.placement3AxisRotateMode ? .purple : .gray)
                    .onChange(of: capture.placement3AxisRotateMode) { _, on in
                        if on { capture.placementDragVerticalMode = false }
                    }
                Toggle("缩放", isOn: $capture.placementPinchScaleMode)
                    .toggleStyle(.button)
                    .tint(capture.placementPinchScaleMode ? .yellow : .gray)
                Button("90°") { capture.rotatePlacement(deltaDegrees: 90) }
                Toggle("开门", isOn: $capture.placementShowSwing)
                    .toggleStyle(.button)
                Toggle("凹槽", isOn: $capture.showVirtualSlotOverlay)
                    .toggleStyle(.button)
            }
            .font(.caption2)
            .buttonStyle(.bordered)

            Text(
                capture.placement3AxisRotateMode
                    ? "手势：单指倾斜(受重力约束) · 双指 Z 轴翻滚 · 双指\(capture.placementPinchScaleMode ? "等比缩放" : "推远拉近")"
                    : (capture.placementDragVerticalMode && capture.placementContactMode == .wallMounted
                        ? "手势：单指调节挂装高度 · 双指水平旋转 · 双指\(capture.placementPinchScaleMode ? "等比缩放" : "推远拉近")"
                        : "手势：单指水平拖动(自动重力贴合) · 双指旋转 · 双指\(capture.placementPinchScaleMode ? "等比缩放" : "前后推远拉近 (1:1)")")
            )
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.secondary)
        }
    }

    // MARK: - Step 1: Sweep Surface + Brush Paint (Default) or 2-Corner / Precision 3-Corner

    private var step1ScanAndSelectDeck: some View {
        VStack(spacing: 8) {
            // Scoping mode switcher (default Brush / 2-Point, with small Precision 3-Point toggle)
            HStack(spacing: 8) {
                Picker(
                    "圈选方式",
                    selection: Binding(
                        get: { capture.scopingMode == .brush ? 0 : 1 },
                        set: { idx in
                            if idx == 0 {
                                capture.scopingMode = .brush
                            } else {
                                capture.scopingMode = capture.isPrecisionCornerEnabled ? .precisionThreePoint : .twoPoint
                            }
                        }
                    )
                ) {
                    Text("涂抹表面").tag(0)
                    Text(capture.isPrecisionCornerEnabled ? "精确3点" : "2点框选").tag(1)
                }
                .pickerStyle(.segmented)

                if capture.scopingMode != .brush {
                    Toggle("精确", isOn: $capture.isPrecisionCornerEnabled)
                        .toggleStyle(.button)
                        .font(.caption2.bold())
                } else {
                    Picker("笔刷", selection: $capture.targetScalePreset) {
                        Text("小").tag(TargetScalePreset.small)
                        Text("中").tag(TargetScalePreset.medium)
                        Text("大").tag(TargetScalePreset.large)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 112)
                }
            }

            // Shape type selector (Auto / Plane / Box / Cylinder / Freeform)
            Picker("形状", selection: $capture.requestedShapeKind) {
                ForEach(FittedShapeKind.allCases, id: \.self) { kind in
                    Text(kind.displayName).tag(kind)
                }
            }
            .pickerStyle(.segmented)

            // Special optical surface tag (Standard / Mirror / Glass Window / Glossy Metal)
            HStack(spacing: 6) {
                Text("表面")
                    .font(.caption2.bold())
                    .foregroundStyle(.secondary)
                Picker("表面特性", selection: $capture.activeOpticalKind) {
                    ForEach(SurfaceOpticalKind.allCases, id: \.self) { opt in
                        Text(opt.displayName).tag(opt)
                    }
                }
                .pickerStyle(.segmented)
            }

            if capture.scopingMode == .brush {
                // Big thumb-friendly Hold-to-Paint button + Eraser / Undo / Clear
                HStack(spacing: 8) {
                    Text(
                        capture.isBrushPaintingActive
                            ? (capture.isBrushEraserMode ? "松手停止擦除..." : "涂抹中 — 扫过整扇门/鞋柜...")
                            : (capture.isBrushEraserMode ? "按住擦除多余区域" : "按住涂抹物体表面")
                    )
                    .font(.subheadline.bold())
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(
                        capture.isBrushPaintingActive
                            ? (capture.isBrushEraserMode ? Color.red : Color.green)
                            : (capture.isBrushEraserMode ? Color.red.opacity(0.75) : Color.blue),
                        in: RoundedRectangle(cornerRadius: 12)
                    )
                    .foregroundStyle(.white)
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { _ in
                                if !capture.isBrushPaintingActive {
                                    capture.beginBrushStroke()
                                }
                            }
                            .onEnded { _ in
                                capture.endBrushStroke()
                            }
                    )

                    Toggle(isOn: $capture.isBrushEraserMode) {
                        Image(systemName: "eraser.fill")
                    }
                    .toggleStyle(.button)
                    .tint(.red)

                    Button {
                        capture.undoLastBrushStroke()
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                    }
                    .buttonStyle(.bordered)
                    .disabled(!capture.canUndoPaintStroke)

                    Button {
                        capture.clearCurrentSelection()
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.bordered)
                    .disabled(capture.paintedSurfaceCount == 0)
                }
            } else {
                let needed = (capture.scopingMode == .precisionThreePoint) ? 3 : 2
                let count = capture.markedCornersWorld.count
                HStack(spacing: 8) {
                    Button {
                        capture.markCornerAtReticle()
                    } label: {
                        Label(
                            count < needed ? "标记第 \(count + 1)/\(needed) 个角点" : "重新标记角点",
                            systemImage: "scope"
                        )
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.borderedProminent)
                    .font(.subheadline.bold())

                    Button {
                        capture.clearCurrentSelection()
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.bordered)
                    .disabled(capture.markedCornersWorld.isEmpty)
                }
            }

            // Primary progression button into Step 2 (or direct Finish!)
            HStack(spacing: 8) {
                Button {
                    capture.proceedToRefineStep()
                } label: {
                    Label("下一步：精校与尺子", systemImage: "slider.horizontal.3")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(!capture.hasValidSelection)

                Button {
                    capture.completeCurrentObject()
                } label: {
                    Label("直接完成 ✓", systemImage: "checkmark.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .disabled(!capture.hasValidSelection)
            }
            .font(.caption.bold())
        }
    }

    // MARK: - Step 2: Focused Refinement (Missing Faces, Ruler Scale, Trim/Align/Flatness) -> Finish!

    private var step2RefineDeck: some View {
        VStack(spacing: 8) {
            Picker("精校工具", selection: $refineSubTool) {
                ForEach(RefineSubTool.allCases, id: \.self) { t in
                    Text(t.rawValue).tag(t)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: refineSubTool) { _, newTool in
                if newTool != .ruler { capture.isRulerTapMode = false }
                if newTool != .tune {
                    capture.is2DCutMode = false
                    capture.is4DoFAlignMode = false
                }
            }

            switch refineSubTool {
            case .faces:
                refineFacesControls
            case .ruler:
                rulerControls
            case .tune:
                tuneControls
            }

            // Clear closed-loop navigation bar: Back to Paint <-> Finish & Inspect 3D Asset
            HStack(spacing: 8) {
                Button {
                    capture.backToScanSelectStep()
                } label: {
                    Label("补涂 / 重选", systemImage: "chevron.left")
                }
                .buttonStyle(.bordered)

                Button {
                    capture.completeCurrentObject()
                } label: {
                    Label("完成并预览 3D 成品", systemImage: "checkmark.seal.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
            }
            .font(.subheadline.bold())
        }
    }

    private var refineFacesControls: some View {
        let faceState = capture.activePrimitive?.faces.first { $0.face == selectedFace }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Picker("形状", selection: $capture.requestedShapeKind) {
                    ForEach(FittedShapeKind.allCases, id: \.self) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
            }

            HStack(spacing: 6) {
                Text("表面")
                    .font(.caption2.bold())
                    .foregroundStyle(.secondary)
                Picker("表面特性", selection: $capture.activeOpticalKind) {
                    ForEach(SurfaceOpticalKind.allCases, id: \.self) { opt in
                        Text(opt.displayName).tag(opt)
                    }
                }
                .pickerStyle(.segmented)
            }

            HStack(spacing: 8) {
                Button(capture.isSimulatorDemoMode ? "模拟新角度" : "手动补拍一帧") {
                    capture.captureKeyframe(isAuto: false)
                }
                .disabled(isCapturingRAW)
                .font(.caption2.bold())
                .buttonStyle(.borderedProminent)

                Toggle("自动补拍", isOn: $capture.autoCaptureEnabled)
                    .font(.caption2)

                Spacer()

                Picker("表面", selection: $selectedFace) {
                    ForEach(PrimitiveFace.allCases, id: \.self) { f in
                        Text(f.displayName).tag(f)
                    }
                }
                .pickerStyle(.menu)
            }

            // Hypothesis buttons for unobserved / back faces
            HStack(spacing: 6) {
                Button("平直") { capture.setFaceHypothesis(selectedFace, hypothesis: .flatDefault) }
                Button("内凹") { capture.setFaceHypothesis(selectedFace, hypothesis: .recessed, offsetMM: hypothesisOffsetMM) }
                Button("凸出") { capture.setFaceHypothesis(selectedFace, hypothesis: .protruding, offsetMM: hypothesisOffsetMM) }
                Button("标为未知") { capture.setFaceHypothesis(selectedFace, hypothesis: .unboundedUnknown) }
                    .tint(.purple)
                Spacer()
                if let fs = faceState {
                    Text("\(fs.observability.rawValue)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
            .font(.caption2)
            .buttonStyle(.bordered)
        }
    }

    private var rulerControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Picker("工具", selection: $capture.selectedToolId) {
                    ForEach(capture.calibrationTools) { tool in
                        Text(String(format: "%@ (%.0fmm)", tool.name, tool.measuredLengthMeters * 1000.0))
                            .tag(tool.id)
                    }
                }
                .pickerStyle(.menu)
                Spacer()
                Button("+ 登记新尺") { showAddToolSheet = true }
                    .font(.caption2).buttonStyle(.bordered)
            }

            HStack(spacing: 6) {
                Button("自动识别") { capture.autoDetectVisualReference() }
                    .font(.caption2.bold())
                    .buttonStyle(.borderedProminent)
                    .tint(.indigo)

                Toggle("点 A/B", isOn: $capture.isRulerTapMode)
                    .toggleStyle(.button)
                    .font(.caption2.bold())
                    .onChange(of: capture.isRulerTapMode) { _, active in
                        if active { capture.is2DCutMode = false }
                    }

                Button("应用尺度") { capture.applyLatestRulerCalibration() }
                    .font(.caption2.bold())
                    .buttonStyle(.borderedProminent)
                    .disabled(capture.latestRulerSolution == nil)

                Button("FP64 精算") { capture.runFP64FactorGraphRefinement() }
                    .font(.caption2.bold())
                    .buttonStyle(.bordered)
                    .tint(.green)
            }

            if let sol = capture.latestRulerSolution {
                Text(
                    String(
                        format: "实测 %.1fmm → 真值 %.1fmm · 系数 ×%.4f (%+.1f%%)",
                        sol.thicknessCompensatedMeters * 1000.0,
                        sol.trueLengthMeters * 1000.0,
                        sol.scaleFactor,
                        sol.relativeErrorPercent
                    )
                )
                .font(.caption2.monospaced())
                .foregroundStyle(.yellow)
            }

            // Direct tape/laser manual dimension entry
            HStack(spacing: 6) {
                Picker("轴", selection: $rulerAxis) {
                    Text("宽").tag(0)
                    Text("高").tag(1)
                    Text("深").tag(2)
                }
                .pickerStyle(.segmented)
                .frame(width: 96)

                TextField("mm", text: $rulerInputMM)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.decimalPad)
                    .font(.caption.monospaced())
                    .frame(width: 72)

                Button("直接录入 (±1mm)") {
                    if let val = Double(rulerInputMM), val >= 20 {
                        capture.applyManualDimension(axis: rulerAxis, measuredMM: val, stdMM: 1.0)
                    }
                }
                .font(.caption2)
                .buttonStyle(.bordered)
            }
        }
    }

    private var tuneControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Picker("微调面", selection: $selectedFace) {
                    ForEach(PrimitiveFace.allCases, id: \.self) { f in
                        Text(f.displayName).tag(f)
                    }
                }
                .pickerStyle(.menu)
                Button("-10mm") { capture.trimFace(selectedFace, deltaMM: -10) }
                    .font(.caption2).buttonStyle(.bordered)
                Button("+10mm") { capture.trimFace(selectedFace, deltaMM: 10) }
                    .font(.caption2).buttonStyle(.bordered)
                Button("查平整度") { capture.runSideProfileFlatnessCheck(face: selectedFace) }
                    .font(.caption2).buttonStyle(.bordered).tint(.pink)
            }

            HStack(spacing: 6) {
                Toggle("2D 划线切分", isOn: $capture.is2DCutMode)
                    .toggleStyle(.button)
                    .font(.caption2)
                    .onChange(of: capture.is2DCutMode) { _, active in
                        if active { capture.isRulerTapMode = false }
                    }
                if capture.cutLineNormalized != nil {
                    Button("清除切线") { capture.clear2DCutLine() }
                        .font(.caption2).buttonStyle(.bordered)
                }
                Toggle("4-DoF 叠图对齐", isOn: $capture.is4DoFAlignMode)
                    .toggleStyle(.button)
                    .font(.caption2)
            }

            if capture.is4DoFAlignMode {
                HStack(spacing: 4) {
                    Button("←X") { capture.shift4DoF(dxMM: -20) }
                    Button("X→") { capture.shift4DoF(dxMM: 20) }
                    Button("↑Z") { capture.shift4DoF(dzMM: -20) }
                    Button("Z↓") { capture.shift4DoF(dzMM: 20) }
                    Button("↺5°") { capture.shift4DoF(dYawDeg: 5) }
                    Button("↻5°") { capture.shift4DoF(dYawDeg: -5) }
                    Button("吸附") { capture.snapRefineAfterRelocalize() }
                        .buttonStyle(.borderedProminent)
                }
                .font(.caption2)
                .buttonStyle(.bordered)
            }

            if let flat = capture.latestFlatnessResult, capture.sideProfileCheckFace == selectedFace {
                Text(
                    String(
                        format: "平整度(%d点): 凸起+%.1fmm · 凹陷-%.1fmm · RMS %.1fmm%@",
                        flat.sampleCount,
                        flat.maxProtrusionMeters * 1000.0,
                        flat.maxRecessMeters * 1000.0,
                        flat.rmsMeters * 1000.0,
                        flat.hasSignificantBump ? " [有凹凸]" : " [平整]"
                    )
                )
                .font(.caption2.monospaced())
                .foregroundStyle(flat.hasSignificantBump ? .pink : .green)
            }
        }
    }

    // MARK: - Top-Right Tools & Library Drawer Sheet

    private var toolsAndLibraryDrawer: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Picker("抽屉分区", selection: $drawerSection) {
                    ForEach(DrawerSection.allCases, id: \.self) { sec in
                        Text(sec.rawValue).tag(sec)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        switch drawerSection {
                        case .library:
                            drawerLibrarySection
                        case .room:
                            RoomLayoutWorkbenchView(
                                capture: capture,
                                onStartTier2PickInAR: {
                                    showToolsDrawer = false
                                    capture.beginTier2CornerRelocalization()
                                }
                            )
                        case .fit:
                            drawerFitSection
                        case .probes:
                            drawerProbesSection
                        case .storage:
                            drawerStorageSection
                        }
                    }
                    .padding(.horizontal)
                }
            }
            .padding(.top, 8)
            .navigationTitle("物体库与高级工具")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { showToolsDrawer = false }
                }
            }
        }
    }

    private var drawerLibrarySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("已保存的单体物体（\(capture.libraryAssets.count)）")
                    .font(.subheadline.bold())
                Spacer()
                Button("+ 手动登记参考物") { showAddRefSheet = true }
                    .font(.caption).buttonStyle(.bordered)
            }

            if capture.libraryAssets.isEmpty {
                Text("暂无已保存物体。完成一次单物体扫描并点击「保存入库」即可在此管理与试放。")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(capture.libraryAssets) { item in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(item.name)\(item.isReferenceItem ? " [参考]" : "") · \(item.rigidity.rawValue)")
                                .font(.caption.bold())
                            Text(
                                String(
                                    format: "%.0f × %.0f × %.0f mm (±%.1fmm)",
                                    item.primitive.widthMeters * 1000,
                                    item.primitive.heightMeters * 1000,
                                    item.primitive.depthMeters * 1000,
                                    item.primitive.widthStdMeters * 1000)
                            )
                            .font(.caption2.monospaced()).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("AR 试放") {
                            capture.startARPlacement(asset: item)
                            showToolsDrawer = false
                        }
                        .font(.caption2).buttonStyle(.borderedProminent)
                        Button(role: .destructive) {
                            capture.deleteLibraryAsset(id: item.id)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                    }
                    .padding(10)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10))
                }
            }
        }
    }

    private var drawerFitSection: some View {
        let eval = capture.currentFitEvaluation()
        return VStack(alignment: .leading, spacing: 10) {
            Toggle("在实时相机画面显示 3D 凹槽墙", isOn: $capture.showVirtualSlotOverlay)
            HStack {
                Text(String(format: "目标槽宽 %.0f ± %.0f mm", capture.slotWidthMM, capture.slotStdMM))
                    .font(.caption.monospaced())
                Slider(value: $capture.slotWidthMM, in: 150...2200, step: 5)
            }
            HStack {
                Text(String(format: "安装余量 %.0f mm", capture.requiredMarginMM))
                    .font(.caption.monospaced())
                Slider(value: $capture.requiredMarginMM, in: 0...30, step: 1)
            }
            Toggle("共享尺子尺度相关性 (Shared Scale)", isOn: $capture.sharedScaleCorrelation)
                .font(.caption)

            if let eval {
                let d = eval.result.decision
                let color: Color = (d == .pass ? .green : (d == .fail ? .red : (d == .blockedByUnknown ? .purple : .orange)))
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(eval.targetName) → \(d.rawValue.uppercased())")
                        .font(.subheadline.monospaced().bold())
                        .foregroundStyle(color)
                    Text(
                        String(
                            format: "预计余量 %.1fmm (±%.1fmm) · 适配概率 %.1f%%",
                            eval.result.expectedClearanceMeters * 1000,
                            eval.result.clearanceStdDevMeters * 1000,
                            eval.result.passProbability * 100
                        )
                    )
                    .font(.caption.monospaced())
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10))
            } else {
                Text("请先在主界面圈选物体或从物体库选择一项。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var drawerProbesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("显示与重力调试")
                .font(.subheadline.bold())
            Toggle("显示真实表面网格线条", isOn: $capture.showSurfaceContours)
            Toggle("显示 ±2σ 误差外壳", isOn: $capture.showUncertaintyShell)
            Toggle("显示 LiDAR 调试蓝点", isOn: $capture.showLiDARDebugPoints)
            Toggle("独立重力向量修正模式 (仅 Pitch/Roll)", isOn: $capture.gravityCorrectionMode)

            if capture.gravityCorrectionMode {
                HStack {
                    Text(String(format: "Pitch %.1f°", capture.manualPitchDegrees)).font(.caption2.monospaced())
                    Slider(value: $capture.manualPitchDegrees, in: -10...10)
                }
                HStack {
                    Text(String(format: "Roll %.1f°", capture.manualRollDegrees)).font(.caption2.monospaced())
                    Slider(value: $capture.manualRollDegrees, in: -10...10)
                }
                Button("重置重力偏移") { capture.resetGravityManualCorrection() }
                    .font(.caption).buttonStyle(.bordered)
            }

            Divider()
            Text("S0 硬件与光学探针")
                .font(.subheadline.bold())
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
                    probeLog =
                        "\(p.modelIdentifier) | \(p.gpuName) RT:\(p.supportsRayTracing) | MultiCam:\(p.supportsMultiCam)(\(p.multiCamSetCount)) | \(rawFlag) | \(p.displayMaxFPS)Hz"
                    if wasRunning { capture.startSession(with: p) }
                }
                .disabled(isCapturingRAW)
                .buttonStyle(.borderedProminent)

                Button(isCapturingRAW ? "采集中..." : "Bayer DNG") {
                    guard !isCapturingRAW else { return }
                    isCapturingRAW = true
                    let wasRunning = capture.isRunning
                    probeLog = "暂停 ARKit 采集线性 Bayer DNG..."
                    Task {
                        if wasRunning { capture.stopSession() }
                        do {
                            let dng = try await opticalProbe.captureSingleBayerRAW()
                            capture.appendBayerRAWProbe(dng)
                            probeLog = "已保存 Bayer DNG: \(dng.count / 1024) KB"
                        } catch {
                            probeLog = "DNG 失败: \(error.localizedDescription)"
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
                    showToolsDrawer = false
                    runShortOLEDSequence()
                }
                .buttonStyle(.bordered)
            }
            .font(.caption)

            Text(probeLog)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var drawerStorageSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("外置目录：\(storage.authorizedDirectoryName)")
                    .font(.caption.monospaced())
                Spacer()
                Button("选择外置盘") { storage.isPickerPresented = true }
                    .buttonStyle(.bordered)
                    .disabled(storage.isBusy)
            }

            HStack(spacing: 8) {
                Button("32MB 测速") { storage.runWriteReadBenchmark(megabytes: 32) }
                    .buttonStyle(.bordered).disabled(storage.isBusy)
                Button("同步并校验") {
                    storage.syncBundleToExternal(capture.ensureBundleCommitted())
                }
                .buttonStyle(.borderedProminent).disabled(storage.isBusy)
                Button("新 Epoch") { capture.bumpPlacementEpoch() }
                    .buttonStyle(.bordered)
            }
            .font(.caption)

            HStack(spacing: 8) {
                Button("分享 JSON 报告") {
                    if let url = capture.exportReadableReportJSON() { shareURL = url }
                }
                .buttonStyle(.bordered)
                Button("分享整包 .rtbundle") {
                    if let url = capture.ensureBundleCommitted() { shareURL = url }
                }
                .buttonStyle(.bordered)
                Button("本地校验") { capture.commitAndVerifyCurrentBundle() }
                    .buttonStyle(.bordered)
            }
            .font(.caption)

            Text("测速：\(storage.lastBenchmarkResult)").font(.caption2.monospaced())
            Text("同步：\(storage.lastSyncResult)").font(.caption2.monospaced())
            if let v = capture.latestVerificationSummary {
                Text("校验：\(v)").font(.caption2.monospaced()).foregroundStyle(.green)
            }
        }
    }

    // MARK: - Helpers & Modal Sheets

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

    private var addEverydayReferenceSheet: some View {
        NavigationStack {
            Form {
                Section("手边日常已知尺寸参考物") {
                    TextField("名称（如 MacBook 14、A4 纸、纸箱）", text: $refName)
                    TextField("宽 (mm)", text: $refW).keyboardType(.decimalPad)
                    TextField("高 (mm)", text: $refH).keyboardType(.decimalPad)
                    TextField("深 (mm)", text: $refD).keyboardType(.decimalPad)
                }
            }
            .navigationTitle("登记参考物")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { showAddRefSheet = false } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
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
                Section("实体文具 / 标尺规格") {
                    TextField("名称（如 30cm 钢尺）", text: $customToolName)
                    Picker("类型", selection: $customToolKind) {
                        ForEach(CalibrationToolKind.allCases, id: \.self) { k in
                            Text(k.displayName).tag(k)
                        }
                    }
                    TextField("实测长度 (mm)", text: $customToolLengthMM).keyboardType(.decimalPad)
                    TextField("厚度视差偏移 (mm)", text: $customToolThicknessMM).keyboardType(.decimalPad)
                    TextField("公差 ± (mm)", text: $customToolToleranceMM).keyboardType(.decimalPad)
                }
                Section("尺度溯源（防止同源重复降方差）") {
                    Picker("由哪把主尺校准", selection: $customToolParentId) {
                        Text("独立主基准").tag("")
                        ForEach(capture.calibrationTools) { t in
                            Text(t.name).tag(t.id)
                        }
                    }
                }
            }
            .navigationTitle("登记个人标尺")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { showAddToolSheet = false } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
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
            probeLog = "已完成 1.5s 手持 OLED RGBW 短序列探针"
        }
    }
}

/// Simultaneous multi-touch screen gesture layer for AR Placement (1-finger drag + 2-finger twist & pinch).
private struct ARPlacementGestureOverlay: UIViewRepresentable {
    let onPan: (Float, Float) -> Void
    let onTwist: (Float) -> Void
    let onPinch: (Float) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPan: onPan, onTwist: onTwist, onPinch: onPinch)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isMultipleTouchEnabled = true

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator

        let rot = UIRotationGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleRotation(_:)))
        rot.delegate = context.coordinator

        let pinch = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePinch(_:)))
        pinch.delegate = context.coordinator

        view.addGestureRecognizer(pan)
        view.addGestureRecognizer(rot)
        view.addGestureRecognizer(pinch)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onPan = onPan
        context.coordinator.onTwist = onTwist
        context.coordinator.onPinch = onPinch
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onPan: (Float, Float) -> Void
        var onTwist: (Float) -> Void
        var onPinch: (Float) -> Void
        private var lastPanPoint: CGPoint = .zero

        init(onPan: @escaping (Float, Float) -> Void, onTwist: @escaping (Float) -> Void, onPinch: @escaping (Float) -> Void) {
            self.onPan = onPan
            self.onTwist = onTwist
            self.onPinch = onPinch
        }

        @objc func handlePan(_ gesture: UIPanGestureRecognizer) {
            guard let view = gesture.view else { return }
            let pt = gesture.location(in: view)
            if gesture.state == .began {
                lastPanPoint = pt
                return
            }
            let dx = Float(pt.x - lastPanPoint.x)
            let dy = Float(pt.y - lastPanPoint.y)
            lastPanPoint = pt
            onPan(dx, dy)
        }

        @objc func handleRotation(_ gesture: UIRotationGestureRecognizer) {
            if gesture.state == .changed {
                onTwist(Float(gesture.rotation))
                gesture.rotation = 0
            }
        }

        @objc func handlePinch(_ gesture: UIPinchGestureRecognizer) {
            if gesture.state == .changed {
                onPinch(Float(gesture.scale))
                gesture.scale = 1.0
            }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            return (gestureRecognizer is UIPinchGestureRecognizer && otherGestureRecognizer is UIRotationGestureRecognizer)
                || (gestureRecognizer is UIRotationGestureRecognizer && otherGestureRecognizer is UIPinchGestureRecognizer)
        }
    }
}
