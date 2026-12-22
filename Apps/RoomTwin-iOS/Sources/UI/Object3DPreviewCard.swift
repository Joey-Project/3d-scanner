import RoomTwinCore
import SceneKit
import SwiftUI
import UIKit
import simd

/// Clean Full-Bleed Step 3 Finished 3D Model Viewer:
/// - Smooth 3-axis trackball + Z-roll + pinch zoom (decoupled from 60Hz ARKit ticks so gestures NEVER reset!)
/// - One button to toggle Textured vs Geometry view
/// - One button to toggle between Virtual 3D Preview Space and Real-World AR Placement
/// - Compact `ⓘ` Info button for dimensions, observability, slot fit, rigidity/material, and naming
/// - Clean bottom Return-to-Refine and Confirm-Save actions (Save & Export modal appears only after Confirm!)
public struct CompletedObjectReviewSheet: View {
    public let snapshot: CompletedObjectSnapshot
    /// Intentionally NOT `@ObservedObject` so 60Hz ARKit telemetry updates never reset SceneKit camera/rotation!
    public let capture: ARKitCaptureController
    public var onDismissToRefine: () -> Void
    public var onStartNextObject: () -> Void

    @State private var objectName: String = ""
    @State private var rigidity: ObjectRigidity = .static
    @State private var surfaceOpticalKind: SurfaceOpticalKind = .standard
    @State private var isReferenceItem: Bool = false
    @State private var addToMeasuredRoom: Bool = true
    @State private var previewMode: Model3DPreviewMode = .texturedBox
    @State private var trimTopCM: Double = 0.0
    @State private var resetTrigger: Int = 0
    @State private var selectedRetakeFace: PrimitiveFace?

    @State private var showInfoSheet: Bool = false
    @State private var showSaveConfirmSheet: Bool = false
    @State private var savedAssetId: String?
    @State private var savedSnapshotId: String?
    @State private var savedAddedToRoom: Bool = false
    @State private var savedName: String = ""
    @State private var savedRigidity: ObjectRigidity = .static
    @State private var savedOpticalKind: SurfaceOpticalKind = .standard
    @State private var savedIsReferenceItem: Bool = false
    @State private var savedTrimTopCM: Double = 0.0
    @State private var saveErrorMessage: String?
    @State private var exportedOBJURL: URL?
    @State private var exportedUSDZURL: URL?

    // Local slot width copy for Info sheet quick check (decoupled from live ARKit loop)
    @State private var infoSlotWidthMM: Double = 620.0

    private var isSavedUpToDate: Bool {
        savedAssetId != nil
            && savedSnapshotId == snapshot.id
            && (!addToMeasuredRoom || savedAddedToRoom)
            && savedName == objectName
            && savedRigidity == rigidity
            && savedOpticalKind == surfaceOpticalKind
            && savedIsReferenceItem == isReferenceItem
            && abs(savedTrimTopCM - trimTopCM) < 1e-4
    }

    public var body: some View {
        ZStack {
            // Full-bleed dark studio background
            LinearGradient(
                colors: [Color(red: 0.08, green: 0.10, blue: 0.15), Color(red: 0.02, green: 0.03, blue: 0.06)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            // Full-screen 3-axis interactive SceneKit canvas (tap any face to retake its photo texture!)
            Interactive3AxisSceneView(
                shape: snapshot.shape,
                primitive: snapshot.primitive,
                textures: snapshot.bakedTextures,
                opticalKind: surfaceOpticalKind,
                previewMode: previewMode,
                realMesh: snapshot.realScannedMesh,
                realMeshVertexColors: snapshot.realMeshVertexColors,
                trimTopMeters: trimTopCM / 100.0,
                contourSegments: snapshot.previewContourSegments,
                resetTrigger: resetTrigger,
                onTapFace: { face in
                    selectedRetakeFace = face
                }
            )
            .ignoresSafeArea()

            // Minimal floating HUD
            VStack {
                // Top minimal floating bar: Return-to-Refine | Object Name & Compact Dim | Info button
                HStack(spacing: 10) {
                    Button {
                        onDismissToRefine()
                    } label: {
                        Label("返回丰富", systemImage: "chevron.left")
                            .font(.subheadline.bold())
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .foregroundStyle(.white)

                    Spacer()

                    VStack(spacing: 1) {
                        Text(objectName.isEmpty ? snapshot.shape.detectedKind.displayName : objectName)
                            .font(.caption.bold())
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(snapshot.shape.summaryReadoutMM)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.green)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.black.opacity(0.45), in: Capsule())

                    Spacer()

                    Button {
                        showInfoSheet = true
                    } label: {
                        Image(systemName: "info.circle.fill")
                            .font(.title3)
                            .padding(8)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .foregroundStyle(.white)
                    .accessibilityLabel("模型详情与命名")
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)

                Spacer()

                // Interactive tap-face photo retake pill (appears when user taps any face on the 3D model!)
                if let face = selectedRetakeFace {
                    HStack(spacing: 8) {
                        Button {
                            capture.suspendedReviewDraft = currentDraft()
                            capture.beginFaceTextureRetake(face: face, snapshot: snapshot)
                        } label: {
                            Label("补拍「\(face.displayName)」正视图贴图", systemImage: "camera.viewfinder")
                                .font(.caption.bold())
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(Color.cyan.opacity(0.92), in: Capsule())
                                .foregroundStyle(.black)
                        }
                        Button {
                            selectedRetakeFace = nil
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.title3)
                                .foregroundStyle(.white.opacity(0.8))
                        }
                    }
                    .padding(.bottom, 6)
                }

                // Subtle gesture hint
                Text("单击任意面可补拍贴图 · 单指 X/Y · 双指 Z 轴/缩放 · 双击复位")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.62))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.black.opacity(0.38), in: Capsule())
                    .padding(.bottom, 6)

                // Clean bottom floating action bar: [贴图/真网格/几何] | [AR试放] | [确认保存]
                HStack(spacing: 10) {
                    Button {
                        switch previewMode {
                        case .texturedBox:
                            previewMode = snapshot.realScannedMesh.isEmpty ? .geometry : .realMesh
                        case .realMesh:
                            previewMode = .geometry
                        case .geometry:
                            previewMode = .texturedBox
                        }
                    } label: {
                        VStack(spacing: 3) {
                            Image(
                                systemName: previewMode == .texturedBox
                                    ? "photo.fill"
                                    : (previewMode == .realMesh ? "square.grid.3x3.topleft.filled" : "cube.transparent")
                            )
                            .font(.body)
                            Text(previewMode.rawValue)
                                .font(.caption2.bold())
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                    }
                    .foregroundStyle(.white)

                    Button {
                        capture.suspendedReviewDraft = currentDraft()
                        capture.switchPreviewToARPlacement(
                            snapshot: snapshot,
                            name: objectName,
                            rigidity: rigidity,
                            opticalKind: surfaceOpticalKind,
                            trimTopMeters: trimTopCM / 100.0
                        )
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: "arkit")
                                .font(.body)
                            Text("AR 试放")
                                .font(.caption2.bold())
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                    }
                    .foregroundStyle(.cyan)

                    Button {
                        refreshExports()
                        showSaveConfirmSheet = true
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.body)
                            Text("确认保存")
                                .font(.caption2.bold())
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(Color.green.opacity(0.88), in: RoundedRectangle(cornerRadius: 14))
                    }
                    .foregroundStyle(.black)
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 16)
            }
        }
        .onAppear {
            if let draft = capture.suspendedReviewDraft, draft.snapshotId == snapshot.id {
                objectName = draft.objectName
                rigidity = draft.rigidity
                surfaceOpticalKind = draft.surfaceOpticalKind
                isReferenceItem = draft.isReferenceItem
                addToMeasuredRoom = draft.addToMeasuredRoom
                trimTopCM = draft.trimTopCM
                savedAssetId = draft.savedAssetId
                savedSnapshotId = draft.savedSnapshotId
                savedAddedToRoom = draft.savedAddedToRoom
                savedName = draft.savedName
                savedRigidity = draft.savedRigidity
                savedOpticalKind = draft.savedOpticalKind
                savedIsReferenceItem = draft.savedIsReferenceItem
                savedTrimTopCM = draft.savedTrimTopCM
            } else {
                surfaceOpticalKind = snapshot.surfaceOpticalKind
                if objectName.isEmpty {
                    switch snapshot.surfaceOpticalKind {
                    case .mirror: objectName = "穿衣镜"
                    case .glassWindow: objectName = "玻璃窗"
                    case .glossyMetal: objectName = "金属柜"
                    case .standard:
                        switch snapshot.shape.detectedKind {
                        case .planar: objectName = "门 / 平面"
                        case .cylinder: objectName = "圆柱物体"
                        case .box, .auto: objectName = "柜体"
                        case .freeform: objectName = "扫描物体"
                        }
                    }
                }
            }
            infoSlotWidthMM = max(150, min(2200, (snapshot.shape.widthMeters * 1000.0) + 25.0))
            capture.slotWidthMM = infoSlotWidthMM
        }
        // Info Sheet (rich dimensions, face observability, material/rigidity, slot fit & naming)
        .sheet(isPresented: $showInfoSheet) {
            infoDetailSheet
        }
        // Save & Export Confirmation Sheet (triggered after pressing "确认保存")
        .sheet(isPresented: $showSaveConfirmSheet) {
            saveAndExportSheet
        }
    }

    // MARK: - Info Popover Sheet

    private var infoDetailSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("物体名称")
                            .font(.subheadline.bold())
                        TextField("如：玄关鞋柜、卧室门、圆凳", text: $objectName)
                            .textFieldStyle(.roundedBorder)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("尺寸与不确定性 (±1σ)")
                            .font(.subheadline.bold())
                        Text(snapshot.applyingTopTrim(trimTopCM / 100.0).shape.summaryReadoutMM)
                            .font(.callout.monospaced().bold())
                            .foregroundStyle(.green)

                        if !snapshot.shape.depthObserved {
                            Label("单面扫描：深度/厚度未观测（未伪造厚度）", systemImage: "info.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }

                        HStack(spacing: 12) {
                            Label("\(snapshot.shape.samplePointCount) 表面点", systemImage: "point.3.connected.trianglepath.dotted")
                            Label("贴图 \(snapshot.bakedTextures.observedFaces.count) 面", systemImage: "photo")
                            Label("\(snapshot.bakedTextures.keyframeCountUsed) 视角", systemImage: "camera")
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                        // Optional top-clutter height trim slider (slices small items sitting on cabinet top in rule-box mode)
                        if snapshot.shape.detectedKind != .planar {
                            Divider()
                            HStack {
                                Text(String(format: "顶部去杂物裁剪: -%.0f cm", trimTopCM))
                                    .font(.caption.monospaced())
                                Slider(value: $trimTopCM, in: 0...25, step: 1)
                            }
                            Text("提示：如需完整保留顶部物品凹凸，可在主预览底部切换到「真实网格」查看并导出。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))

                    VStack(alignment: .leading, spacing: 8) {
                        Text("物理属性与表面材质")
                            .font(.subheadline.bold())
                        Picker("属性", selection: $rigidity) {
                            Text("刚性静止").tag(ObjectRigidity.static)
                            Text("可动(门/抽屉)").tag(ObjectRigidity.articulated)
                            Text("软性材料").tag(ObjectRigidity.soft)
                        }
                        .pickerStyle(.segmented)

                        Picker("表面材质", selection: $surfaceOpticalKind) {
                            ForEach(SurfaceOpticalKind.allCases, id: \.self) { opt in
                                Text(opt.displayName).tag(opt)
                            }
                        }
                        .pickerStyle(.segmented)

                        if surfaceOpticalKind.excludesFromRigidLocalization {
                            Label("已标为\(surfaceOpticalKind.displayName)：自动排除出重定位锚点池", systemImage: "sparkles")
                                .font(.caption2)
                                .foregroundStyle(.cyan)
                        }
                    }

                    if snapshot.shape.detectedKind == .box || snapshot.shape.detectedKind == .freeform {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("各面观测状态")
                                .font(.subheadline.bold())
                            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                                ForEach(snapshot.primitive.faces, id: \.face) { f in
                                    HStack(spacing: 4) {
                                        Circle()
                                            .fill(faceColor(f.observability))
                                            .frame(width: 8, height: 8)
                                        Text(f.face.displayName)
                                            .font(.caption2.bold())
                                        Spacer()
                                        Text(f.observability.rawValue)
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(6)
                                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                                }
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("快速凹槽宽试算")
                            .font(.subheadline.bold())
                        HStack {
                            Text(String(format: "目标槽宽 %.0fmm", infoSlotWidthMM))
                                .font(.caption.monospaced())
                            Slider(value: $infoSlotWidthMM, in: 150...2200, step: 5)
                                .onChange(of: infoSlotWidthMM) { _, val in
                                    capture.slotWidthMM = val
                                }
                        }
                        if let eval = capture.evaluateSlotFit(
                            for: snapshot.primitive,
                            targetName: objectName.isEmpty ? "当前扫描成品" : objectName,
                            slotWidthMMOverride: infoSlotWidthMM
                        ) {
                            let d = eval.result.decision
                            let c: Color = (d == .pass ? .green : (d == .fail ? .red : (d == .blockedByUnknown ? .purple : .orange)))
                            Text(
                                String(
                                    format: "%@ · 余量 %.1f±%.1fmm · P=%.1f%%",
                                    d.rawValue.uppercased(),
                                    eval.result.expectedClearanceMeters * 1000,
                                    eval.result.clearanceStdDevMeters * 1000,
                                    eval.result.passProbability * 100
                                )
                            )
                            .font(.caption.monospaced().bold())
                            .foregroundStyle(c)
                        }
                    }
                    .padding(12)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
                .padding(14)
            }
            .navigationTitle("模型信息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showInfoSheet = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: - Save & Export Confirmation Sheet

    private var saveAndExportSheet: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("确认名称并保存")
                        .font(.subheadline.bold())
                    TextField("物体名称（如：玄关鞋柜）", text: $objectName)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: objectName) { _, _ in
                            refreshExports()
                        }
                }

                Toggle("按真实 AR 坐标加入当前房间（同屏 LOD 1 可见）", isOn: $addToMeasuredRoom)
                    .font(.caption)
                Toggle("同时登记为个人尺寸参考物", isOn: $isReferenceItem)
                    .font(.caption)

                HStack(spacing: 10) {
                    Button {
                        _ = saveAsset()
                    } label: {
                        Label(
                            isSavedUpToDate ? "已保存 ✓" : (savedAssetId != nil ? "更新记录" : "保存入库"),
                            systemImage: isSavedUpToDate ? "checkmark.circle.fill" : "square.and.arrow.down"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(isSavedUpToDate ? .green : .blue)

                    Button {
                        let ok = isSavedUpToDate || saveAsset()
                        if ok {
                            showSaveConfirmSheet = false
                            onStartNextObject()
                        }
                    } label: {
                        Label("保存并扫下一件", systemImage: "arrow.right.circle.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                }
                .font(.subheadline.bold())

                if let err = saveErrorMessage {
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(.red)
                }

                Divider()

                Text("导出与分享（可 AirDrop 到 Mac 预览）")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    if let usdzURL = exportedUSDZURL {
                        ShareLink(item: usdzURL) {
                            Label("带贴图 (.usdz)", systemImage: "cube.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.indigo)
                    }
                    if let objURL = exportedOBJURL {
                        ShareLink(item: objURL) {
                            Label("纯几何 (.obj)", systemImage: "square.and.arrow.up")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .font(.caption.bold())

                Spacer()
            }
            .padding(16)
            .navigationTitle("保存与导出")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { showSaveConfirmSheet = false }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func refreshExports() {
        let effectiveSnapshot = snapshot.applyingTopTrim(trimTopCM / 100.0)
        exportedOBJURL = capture.exportSnapshotToOBJFile(
            snapshot: effectiveSnapshot,
            name: objectName,
            rigidity: rigidity,
            opticalKind: surfaceOpticalKind,
            trimTopMeters: 0.0
        )
        exportedUSDZURL = SurfaceTextureBaker.exportTexturedUSDZ(
            shape: effectiveSnapshot.shape,
            primitive: effectiveSnapshot.primitive,
            textures: effectiveSnapshot.bakedTextures,
            opticalKind: surfaceOpticalKind,
            name: objectName,
            previewMode: previewMode,
            realMesh: effectiveSnapshot.realScannedMesh,
            realMeshVertexColors: effectiveSnapshot.realMeshVertexColors,
            trimTopMeters: 0.0
        )
    }

    private func currentDraft() -> ObjectReviewDraft {
        ObjectReviewDraft(
            snapshotId: snapshot.id,
            objectName: objectName,
            rigidity: rigidity,
            surfaceOpticalKind: surfaceOpticalKind,
            isReferenceItem: isReferenceItem,
            addToMeasuredRoom: addToMeasuredRoom,
            trimTopCM: trimTopCM,
            savedAssetId: savedAssetId,
            savedSnapshotId: savedSnapshotId,
            savedAddedToRoom: savedAddedToRoom,
            savedName: savedName,
            savedRigidity: savedRigidity,
            savedOpticalKind: savedOpticalKind,
            savedIsReferenceItem: savedIsReferenceItem,
            savedTrimTopCM: savedTrimTopCM
        )
    }

    @discardableResult
    private func saveAsset() -> Bool {
        let targetId = savedAssetId ?? UUID().uuidString
        let effectiveSnapshot = snapshot.applyingTopTrim(trimTopCM / 100.0)
        let ok = capture.saveActiveObjectToLibrary(
            assetId: targetId,
            name: objectName,
            rigidity: rigidity,
            isReference: isReferenceItem,
            opticalKind: surfaceOpticalKind,
            bakedTextures: effectiveSnapshot.bakedTextures,
            overridePrimitive: effectiveSnapshot.primitive,
            overrideShape: effectiveSnapshot.shape
        )
        if ok {
            if addToMeasuredRoom {
                capture.addSnapshotToMeasuredRoom(
                    snapshot: effectiveSnapshot, name: objectName, rigidity: rigidity, opticalKind: surfaceOpticalKind)
            }
            refreshExports()
            savedAssetId = targetId
            savedSnapshotId = snapshot.id
            if addToMeasuredRoom {
                savedAddedToRoom = true
            }
            savedName = objectName
            savedRigidity = rigidity
            savedOpticalKind = surfaceOpticalKind
            savedIsReferenceItem = isReferenceItem
            savedTrimTopCM = trimTopCM
            saveErrorMessage = nil
        } else {
            saveErrorMessage = "保存失败，请检查设备存储空间后重试（当前成品已保留）"
        }
        return ok
    }

    private func faceColor(_ obs: ObservabilitySource) -> Color {
        switch obs {
        case .observed: return .green
        case .userMeasured: return .cyan
        case .constrained: return .mint
        case .inferred, .userAssumed: return .orange
        case .unknown: return .purple
        }
    }
}

/// True 3-Axis Interactive SceneKit View:
/// - 1-finger drag: smooth world-space X/Y trackball rotation around object center
/// - 2-finger twist: smooth Z-axis roll rotation
/// - 2-finger pinch: smooth zoom
/// - Double-tap: reset to clean isometric angle
/// Never recreates the scene on unrelated parent ticks; preserves current 3-axis orientation when toggling Texture <-> Geometry!
private struct Interactive3AxisSceneView: UIViewRepresentable {
    let shape: FittedShapeState
    let primitive: PrimitiveBoxState
    let textures: BakedObjectTextures
    let opticalKind: SurfaceOpticalKind
    let previewMode: Model3DPreviewMode
    let realMesh: RealScannedTriangleMesh
    let realMeshVertexColors: [SIMD4<Float>]
    let trimTopMeters: Double
    let contourSegments: [(SIMD3<Float>, SIMD3<Float>)]
    let resetTrigger: Int
    let onTapFace: (PrimitiveFace) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onTapFace: onTapFace)
    }

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.backgroundColor = .clear
        view.allowsCameraControl = false
        view.autoenablesDefaultLighting = false
        view.antialiasingMode = .multisampling4X

        let (scene, root) = SurfaceTextureBaker.buildPreviewScene(
            shape: shape,
            primitive: primitive,
            textures: textures,
            opticalKind: opticalKind,
            previewMode: previewMode,
            realMesh: realMesh,
            realMeshVertexColors: realMeshVertexColors,
            trimTopMeters: trimTopMeters,
            contourSegments: contourSegments
        )
        view.scene = scene
        context.coordinator.modelRoot = root
        context.coordinator.cameraNode = scene.rootNode.childNode(withName: "RoomTwinPreviewCamera", recursively: false)
        context.coordinator.defaultCameraZ = context.coordinator.cameraNode?.position.z ?? 1.8
        context.coordinator.lastPreviewMode = previewMode
        context.coordinator.lastOpticalKind = opticalKind
        context.coordinator.lastTrimTop = trimTopMeters
        context.coordinator.lastResetTrigger = resetTrigger

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator

        let roll = UIRotationGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleRoll(_:)))
        roll.delegate = context.coordinator

        let pinch = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePinch(_:)))
        pinch.delegate = context.coordinator

        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2

        let singleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleSingleTap(_:)))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)

        view.addGestureRecognizer(pan)
        view.addGestureRecognizer(roll)
        view.addGestureRecognizer(pinch)
        view.addGestureRecognizer(doubleTap)
        view.addGestureRecognizer(singleTap)
        return view
    }

    func updateUIView(_ uiView: SCNView, context: Context) {
        let coord = context.coordinator
        if coord.lastPreviewMode != previewMode || coord.lastOpticalKind != opticalKind
            || abs(coord.lastTrimTop - trimTopMeters) > 0.002
        {
            let savedOrientation = coord.modelRoot?.simdOrientation
            let savedCamZ = coord.cameraNode?.position.z

            let (scene, root) = SurfaceTextureBaker.buildPreviewScene(
                shape: shape,
                primitive: primitive,
                textures: textures,
                opticalKind: opticalKind,
                previewMode: previewMode,
                realMesh: realMesh,
                realMeshVertexColors: realMeshVertexColors,
                trimTopMeters: trimTopMeters,
                contourSegments: contourSegments
            )
            if let savedOrientation {
                root.simdOrientation = savedOrientation
            }
            if let cam = scene.rootNode.childNode(withName: "RoomTwinPreviewCamera", recursively: false), let savedCamZ {
                cam.position.z = savedCamZ
            }
            uiView.scene = scene
            coord.modelRoot = root
            coord.cameraNode = scene.rootNode.childNode(withName: "RoomTwinPreviewCamera", recursively: false)
            coord.lastPreviewMode = previewMode
            coord.lastOpticalKind = opticalKind
            coord.lastTrimTop = trimTopMeters
        }
        if coord.lastResetTrigger != resetTrigger {
            coord.resetView()
            coord.lastResetTrigger = resetTrigger
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        weak var modelRoot: SCNNode?
        weak var cameraNode: SCNNode?
        var defaultCameraZ: Float = 1.8
        var lastPreviewMode: Model3DPreviewMode = .texturedBox
        var lastOpticalKind: SurfaceOpticalKind = .standard
        var lastTrimTop: Double = 0.0
        var lastResetTrigger: Int = 0
        var onTapFace: (PrimitiveFace) -> Void
        private var lastPanPoint: CGPoint = .zero

        init(onTapFace: @escaping (PrimitiveFace) -> Void) {
            self.onTapFace = onTapFace
        }

        @objc func handleSingleTap(_ gesture: UITapGestureRecognizer) {
            guard let scnView = gesture.view as? SCNView else { return }
            let pt = gesture.location(in: scnView)
            let hits = scnView.hitTest(pt, options: [.searchMode: SCNHitTestSearchMode.closest.rawValue])
            guard let first = hits.first else { return }
            let faceOrder: [PrimitiveFace]
            if first.node.geometry is SCNCylinder {
                // SCNCylinder element order: 0: Side wall (Front), 1: Top cap, 2: Bottom cap
                faceOrder = [.frontPosZ, .topPosY, .bottomNegY]
            } else if first.node.geometry is SCNBox {
                // SCNBox element order: 0:+Z Front, 1:+X Right, 2:-Z Back, 3:-X Left, 4:+Y Top, 5:-Y Bottom
                faceOrder = [.frontPosZ, .rightPosX, .backNegZ, .leftNegX, .topPosY, .bottomNegY]
            } else {
                return
            }
            let idx = first.geometryIndex
            if idx >= 0 && idx < faceOrder.count {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                onTapFace(faceOrder[idx])
            }
        }

        @objc func handlePan(_ gesture: UIPanGestureRecognizer) {
            guard let root = modelRoot, let view = gesture.view else { return }
            let pt = gesture.location(in: view)
            if gesture.state == .began {
                lastPanPoint = pt
                return
            }
            let dx = Float(pt.x - lastPanPoint.x)
            let dy = Float(pt.y - lastPanPoint.y)
            lastPanPoint = pt

            // Screen-space trackball: horizontal drag rotates around screen Y, vertical drag rotates around screen X!
            let yawQ = simd_quatf(angle: dx * 0.011, axis: SIMD3<Float>(0, 1, 0))
            let pitchQ = simd_quatf(angle: dy * 0.011, axis: SIMD3<Float>(1, 0, 0))
            root.simdOrientation = simd_normalize(yawQ * pitchQ * root.simdOrientation)
        }

        @objc func handleRoll(_ gesture: UIRotationGestureRecognizer) {
            guard let root = modelRoot else { return }
            if gesture.state == .changed {
                let rollQ = simd_quatf(angle: Float(-gesture.rotation), axis: SIMD3<Float>(0, 0, 1))
                root.simdOrientation = simd_normalize(rollQ * root.simdOrientation)
                gesture.rotation = 0
            }
        }

        @objc func handlePinch(_ gesture: UIPinchGestureRecognizer) {
            guard let cam = cameraNode else { return }
            if gesture.state == .changed {
                let nextZ = cam.position.z / Float(max(0.25, gesture.scale))
                cam.position.z = min(8.0, max(0.30, nextZ))
                gesture.scale = 1.0
            }
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            resetView()
        }

        func resetView() {
            SCNTransaction.begin()
            SCNTransaction.animationDuration = 0.25
            modelRoot?.simdOrientation =
                simd_quatf(angle: 0.28, axis: SIMD3<Float>(1, 0, 0))
                * simd_quatf(angle: -0.48, axis: SIMD3<Float>(0, 1, 0))
            cameraNode?.position.z = defaultCameraZ
            SCNTransaction.commit()
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            // Allow simultaneous 2-finger pinch (zoom) + twist (Z-axis roll)!
            return (gestureRecognizer is UIPinchGestureRecognizer && otherGestureRecognizer is UIRotationGestureRecognizer)
                || (gestureRecognizer is UIRotationGestureRecognizer && otherGestureRecognizer is UIPinchGestureRecognizer)
        }
    }
}
