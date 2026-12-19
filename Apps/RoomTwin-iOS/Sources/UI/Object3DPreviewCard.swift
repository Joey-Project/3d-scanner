import RoomTwinCore
import SceneKit
import SwiftUI
import simd

/// Step 3 Closed-Loop Finished Object Review Sheet:
/// Interactive 1-finger 3D orbit wireframe preview + full dimension/uncertainty report
/// + face observability provenance + direct save to Personal Library + quick 4-state slot fit.
public struct CompletedObjectReviewSheet: View {
    public let snapshot: CompletedObjectSnapshot
    @ObservedObject public var capture: ARKitCaptureController
    public var onDismissToRefine: () -> Void
    public var onStartNextObject: () -> Void

    @State private var objectName: String = ""
    @State private var rigidity: ObjectRigidity = .static
    @State private var surfaceOpticalKind: SurfaceOpticalKind = .standard
    @State private var isReferenceItem: Bool = false
    @State private var addToMeasuredRoom: Bool = true
    @State private var yawAngle: Float = 0.55
    @State private var pitchAngle: Float = 0.35
    @State private var showTexturedPreview: Bool = true
    @State private var savedConfirmation: Bool = false
    @State private var exportedOBJURL: URL?
    @State private var exportedUSDZURL: URL?

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // 1. Interactive 3D Viewer (Real Camera Baked Textures via SceneKit <-> Wireframe Compare)
                    VStack(spacing: 6) {
                        HStack {
                            Picker("3D 视图", selection: $showTexturedPreview) {
                                Text("实拍贴图 (3D)").tag(true)
                                Text("几何线框").tag(false)
                            }
                            .pickerStyle(.segmented)
                            Spacer()
                            Text("实拍 \(snapshot.bakedTextures.observedFaces.count) 面")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.cyan)
                        }

                        ZStack(alignment: .bottomLeading) {
                            if showTexturedPreview {
                                SceneKitTexturedObjectView(
                                    scene: SurfaceTextureBaker.buildTexturedScene(
                                        shape: snapshot.shape,
                                        primitive: snapshot.primitive,
                                        textures: snapshot.bakedTextures,
                                        opticalKind: surfaceOpticalKind,
                                        showWireframeEdges: true
                                    )
                                )
                            } else {
                                Object3DOrbitPreviewCanvas(
                                    shape: snapshot.shape,
                                    contourSegments: snapshot.previewContourSegments,
                                    yaw: yawAngle,
                                    pitch: pitchAngle
                                )
                                .gesture(
                                    DragGesture()
                                        .onChanged { value in
                                            yawAngle += Float(value.translation.width) * 0.0008
                                            pitchAngle = min(1.2, max(-0.9, pitchAngle + Float(value.translation.height) * 0.0008))
                                        }
                                )
                            }

                            Text("单指拖动 360° 旋转 · 双指缩放 · \(snapshot.shape.detectedKind.displayName)")
                                .font(.caption2.monospaced())
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(.black.opacity(0.55), in: Capsule())
                                .foregroundStyle(.white.opacity(0.85))
                                .padding(8)
                        }
                        .frame(height: 260)
                        .background(
                            LinearGradient(
                                colors: [Color(red: 0.07, green: 0.09, blue: 0.14), Color(red: 0.03, green: 0.04, blue: 0.07)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            in: RoundedRectangle(cornerRadius: 16)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                    }

                    // 2. Dimensions & Uncertainty Card
                    VStack(alignment: .leading, spacing: 6) {
                        Text("测量结果与不确定性 (±1σ)")
                            .font(.subheadline.bold())
                        Text(snapshot.shape.summaryReadoutMM)
                            .font(.callout.monospaced().bold())
                            .foregroundStyle(.green)

                        if !snapshot.shape.depthObserved {
                            Label("单面扫描：深度/厚度未观测（可开门补拍侧面或手工录入厚度）", systemImage: "info.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }

                        HStack(spacing: 12) {
                            Label("\(snapshot.shape.samplePointCount) 表面点", systemImage: "point.3.connected.trianglepath.dotted")
                            Label("\(snapshot.keyframeCount) 关键帧", systemImage: "camera")
                            if snapshot.shape.hasUnboundedUnknownFace {
                                Label("含未知面", systemImage: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.purple)
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))

                    // 3. Face Observability & Hypothesis Summary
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

                    // 4. Quick 4-State Virtual Slot Fit Check
                    VStack(alignment: .leading, spacing: 6) {
                        Text("快速虚拟凹槽试放")
                            .font(.subheadline.bold())
                        HStack {
                            Text(String(format: "目标槽宽 %.0fmm", capture.slotWidthMM))
                                .font(.caption.monospaced())
                            Slider(value: $capture.slotWidthMM, in: 150...2200, step: 5)
                        }
                        if let eval = capture.currentFitEvaluation() {
                            let d = eval.result.decision
                            let c: Color = (d == .pass ? .green : (d == .fail ? .red : (d == .blockedByUnknown ? .purple : .orange)))
                            Text(
                                String(
                                    format: "%@ · 余量 %.1f±%.1fmm · P(fit)=%.1f%%",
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

                    // 5. Name & Save to Personal Library
                    VStack(alignment: .leading, spacing: 8) {
                        Text("保存到个人物体库")
                            .font(.subheadline.bold())
                        TextField("物体名称（如：玄关鞋柜、卧室门、圆凳）", text: $objectName)
                            .textFieldStyle(.roundedBorder)
                        HStack {
                            Picker("属性", selection: $rigidity) {
                                Text("刚性静止").tag(ObjectRigidity.static)
                                Text("可动(门/抽屉)").tag(ObjectRigidity.articulated)
                                Text("软性材料").tag(ObjectRigidity.soft)
                            }
                            .pickerStyle(.segmented)
                        }
                        HStack(spacing: 6) {
                            Text("材质")
                                .font(.caption2.bold())
                                .foregroundStyle(.secondary)
                            Picker("表面材质", selection: $surfaceOpticalKind) {
                                ForEach(SurfaceOpticalKind.allCases, id: \.self) { opt in
                                    Text(opt.displayName).tag(opt)
                                }
                            }
                            .pickerStyle(.segmented)
                        }
                        if surfaceOpticalKind.excludesFromRigidLocalization {
                            Label("已标记为\(surfaceOpticalKind.displayName)：自动排除出重定位锚点池，避免镜像/窗外误匹配", systemImage: "sparkles")
                                .font(.caption2)
                                .foregroundStyle(.cyan)
                        }
                        Toggle("同时按真实 AR 坐标加入当前房间（同屏 LOD 1 可见）", isOn: $addToMeasuredRoom)
                            .font(.caption)
                        Toggle("同时登记为个人尺寸参考物", isOn: $isReferenceItem)
                            .font(.caption)

                        HStack(spacing: 10) {
                            Button {
                                saveAsset()
                            } label: {
                                Label(
                                    savedConfirmation ? "已保存入库" : "仅保存入库",
                                    systemImage: savedConfirmation ? "checkmark.circle.fill" : "square.and.arrow.down"
                                )
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .tint(savedConfirmation ? .green : .blue)

                            Button {
                                if !savedConfirmation {
                                    saveAsset()
                                }
                                onStartNextObject()
                            } label: {
                                Label("保存并扫下一件", systemImage: "arrow.right.circle.fill")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.green)
                        }
                        .font(.subheadline.bold())

                        HStack(spacing: 8) {
                            if let usdzURL = exportedUSDZURL {
                                ShareLink(item: usdzURL) {
                                    Label("带贴图 3D (.usdz)", systemImage: "cube.fill")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.indigo)
                                .font(.caption.bold())
                            }
                            if let url = exportedOBJURL {
                                ShareLink(item: url) {
                                    Label("几何 (.obj)", systemImage: "square.and.arrow.up")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                                .font(.caption.bold())
                            }
                        }
                    }
                    .padding(12)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
                .padding(14)
            }
            .navigationTitle("3/3 · 单体数字孪生成品")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("返回继续精校") {
                        onDismissToRefine()
                    }
                }
            }
            .onAppear {
                surfaceOpticalKind = snapshot.surfaceOpticalKind
                if objectName.isEmpty {
                    switch snapshot.surfaceOpticalKind {
                    case .mirror: objectName = "穿衣镜 / 镜面"
                    case .glassWindow: objectName = "玻璃 / 窗户"
                    case .glossyMetal: objectName = "亮面金属柜"
                    case .standard:
                        switch snapshot.shape.detectedKind {
                        case .planar: objectName = "门 / 平面"
                        case .cylinder: objectName = "圆柱物体"
                        case .box, .auto: objectName = "柜体 / 家具"
                        case .freeform: objectName = "自由曲面物体"
                        }
                    }
                }
                capture.slotWidthMM = max(150, min(2200, (snapshot.shape.widthMeters * 1000.0) + 25.0))
                refreshExports()
            }
        }
    }

    private func refreshExports() {
        exportedOBJURL = capture.exportSnapshotToOBJFile(
            snapshot: snapshot, name: objectName, rigidity: rigidity, opticalKind: surfaceOpticalKind)
        let scene = SurfaceTextureBaker.buildTexturedScene(
            shape: snapshot.shape,
            primitive: snapshot.primitive,
            textures: snapshot.bakedTextures,
            opticalKind: surfaceOpticalKind,
            showWireframeEdges: false
        )
        exportedUSDZURL = SurfaceTextureBaker.exportTexturedUSDZ(scene: scene, name: objectName)
    }

    private func saveAsset() {
        capture.saveActiveObjectToLibrary(
            name: objectName,
            rigidity: rigidity,
            isReference: isReferenceItem,
            opticalKind: surfaceOpticalKind
        )
        if addToMeasuredRoom {
            capture.addSnapshotToMeasuredRoom(
                snapshot: snapshot, name: objectName, rigidity: rigidity, opticalKind: surfaceOpticalKind)
        }
        refreshExports()
        savedConfirmation = true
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

/// Native SceneKit interactive 3D textured viewer with smooth orbit & zoom.
private struct SceneKitTexturedObjectView: UIViewRepresentable {
    let scene: SCNScene

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.backgroundColor = .clear
        view.allowsCameraControl = true
        view.autoenablesDefaultLighting = false
        view.antialiasingMode = .multisampling4X
        view.scene = scene
        return view
    }

    func updateUIView(_ uiView: SCNView, context: Context) {
        uiView.scene = scene
    }
}

/// Pure SwiftUI Canvas 3D orthographic/perspective orbit preview for the finished single object.
private struct Object3DOrbitPreviewCanvas: View {
    let shape: FittedShapeState
    let contourSegments: [(SIMD3<Float>, SIMD3<Float>)]
    let yaw: Float
    let pitch: Float

    var body: some View {
        Canvas { ctx, size in
            let maxDim = max(0.25, Float(max(shape.widthMeters, max(shape.heightMeters, shape.depthMeters))))
            let scale = Float(min(size.width, size.height)) * 0.62 / maxDim
            let rotY = simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0))
            let rotX = simd_quatf(angle: pitch, axis: SIMD3<Float>(1, 0, 0))
            let rot = rotX * rotY

            func project(_ p: SIMD3<Float>) -> CGPoint {
                let r = rot.act(p)
                let persp: Float = 1.0 / max(0.35, 1.0 - r.z / (maxDim * 3.5))
                let sx = Float(size.width * 0.5) + r.x * scale * persp
                let sy = Float(size.height * 0.5) - r.y * scale * persp
                return CGPoint(x: CGFloat(sx), y: CGFloat(sy))
            }

            // 1. Real scanned contour segments (subtle teal)
            if !contourSegments.isEmpty {
                var contourPath = Path()
                for (a, b) in contourSegments {
                    contourPath.move(to: project(a))
                    contourPath.addLine(to: project(b))
                }
                ctx.stroke(contourPath, with: .color(.cyan.opacity(0.35)), lineWidth: 1.0)
            }

            // 2. Parametric fitted wireframe
            var primaryPath = Path()
            let hw = Float(shape.widthMeters * 0.5)
            let hh = Float(shape.heightMeters * 0.5)
            let hd = Float(shape.depthMeters * 0.5)

            switch shape.detectedKind {
            case .planar:
                let pw = Float(shape.planeWidthMeters * 0.5)
                let ph = Float(shape.planeHeightMeters * 0.5)
                let corners = [
                    SIMD3<Float>(-pw, -ph, 0), SIMD3<Float>(pw, -ph, 0),
                    SIMD3<Float>(pw, ph, 0), SIMD3<Float>(-pw, ph, 0),
                ]
                for i in 0..<4 {
                    primaryPath.move(to: project(corners[i]))
                    primaryPath.addLine(to: project(corners[(i + 1) % 4]))
                }
                ctx.stroke(primaryPath, with: .color(.green), lineWidth: 2.5)

            case .cylinder:
                let r = Float(shape.cylinderRadiusMeters)
                let ch = Float(shape.cylinderHeightMeters * 0.5)
                let segs = 32
                for i in 0..<segs {
                    let a0 = Float(i) / Float(segs) * 2.0 * Float.pi
                    let a1 = Float(i + 1) / Float(segs) * 2.0 * Float.pi
                    let t0 = SIMD3<Float>(cos(a0) * r, ch, sin(a0) * r)
                    let t1 = SIMD3<Float>(cos(a1) * r, ch, sin(a1) * r)
                    let b0 = SIMD3<Float>(cos(a0) * r, -ch, sin(a0) * r)
                    let b1 = SIMD3<Float>(cos(a1) * r, -ch, sin(a1) * r)
                    primaryPath.move(to: project(t0))
                    primaryPath.addLine(to: project(t1))
                    primaryPath.move(to: project(b0))
                    primaryPath.addLine(to: project(b1))
                    if i % 8 == 0 {
                        primaryPath.move(to: project(b0))
                        primaryPath.addLine(to: project(t0))
                    }
                }
                ctx.stroke(primaryPath, with: .color(.green), lineWidth: 2.2)

            case .box, .freeform, .auto:
                if !shape.depthObserved {
                    let corners = [
                        SIMD3<Float>(-hw, -hh, 0), SIMD3<Float>(hw, -hh, 0),
                        SIMD3<Float>(hw, hh, 0), SIMD3<Float>(-hw, hh, 0),
                    ]
                    for i in 0..<4 {
                        primaryPath.move(to: project(corners[i]))
                        primaryPath.addLine(to: project(corners[(i + 1) % 4]))
                    }
                    ctx.stroke(primaryPath, with: .color(.green), lineWidth: 2.4)
                } else {
                    let c: [SIMD3<Float>] = [
                        SIMD3(-hw, -hh, -hd), SIMD3(hw, -hh, -hd), SIMD3(hw, hh, -hd), SIMD3(-hw, hh, -hd),
                        SIMD3(-hw, -hh, hd), SIMD3(hw, -hh, hd), SIMD3(hw, hh, hd), SIMD3(-hw, hh, hd),
                    ]
                    let edges = [
                        (0, 1), (1, 2), (2, 3), (3, 0),
                        (4, 5), (5, 6), (6, 7), (7, 4),
                        (0, 4), (1, 5), (2, 6), (3, 7),
                    ]
                    for (a, b) in edges {
                        primaryPath.move(to: project(c[a]))
                        primaryPath.addLine(to: project(c[b]))
                    }
                    ctx.stroke(primaryPath, with: .color(shape.detectedKind == .freeform ? .mint : .green), lineWidth: 2.2)
                }
            }
        }
    }
}
