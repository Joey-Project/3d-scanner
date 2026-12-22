import RoomTwinCore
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
    @State private var isReferenceItem: Bool = false
    @State private var yawAngle: Float = 0.55
    @State private var pitchAngle: Float = 0.35
    @State private var savedAssetId: String?
    @State private var savedName: String = ""
    @State private var savedRigidity: ObjectRigidity = .static
    @State private var savedIsReferenceItem: Bool = false
    @State private var saveErrorMessage: String?

    private var isSavedUpToDate: Bool {
        savedAssetId != nil
            && savedName == objectName
            && savedRigidity == rigidity
            && savedIsReferenceItem == isReferenceItem
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // 1. Interactive 3D Orbit Wireframe Viewer
                    Object3DOrbitPreviewCanvas(
                        shape: snapshot.shape,
                        contourSegments: snapshot.previewContourSegments,
                        yaw: yawAngle,
                        pitch: pitchAngle
                    )
                    .frame(height: 240)
                    .background(
                        LinearGradient(
                            colors: [Color(red: 0.07, green: 0.09, blue: 0.14), Color(red: 0.03, green: 0.04, blue: 0.07)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        in: RoundedRectangle(cornerRadius: 16)
                    )
                    .overlay(alignment: .bottomLeading) {
                        Text("单指拖动 360° 旋转检视 · \(snapshot.shape.detectedKind.displayName)")
                            .font(.caption2.monospaced())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.black.opacity(0.55), in: Capsule())
                            .foregroundStyle(.white.opacity(0.85))
                            .padding(8)
                    }
                    .gesture(
                        DragGesture()
                            .onChanged { value in
                                yawAngle += Float(value.translation.width) * 0.0008
                                pitchAngle = min(1.2, max(-0.9, pitchAngle + Float(value.translation.height) * 0.0008))
                            }
                    )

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
                        if let eval = capture.evaluateSlotFit(
                            for: snapshot.primitive, targetName: objectName.isEmpty ? "当前扫描成品" : objectName)
                        {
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
                        Toggle("同时登记为个人尺寸参考物", isOn: $isReferenceItem)
                            .font(.caption)

                        HStack(spacing: 10) {
                            Button {
                                _ = saveAsset()
                            } label: {
                                Label(
                                    isSavedUpToDate ? "已保存入库" : (savedAssetId != nil ? "更新已存记录" : "仅保存入库"),
                                    systemImage: isSavedUpToDate ? "checkmark.circle.fill" : "square.and.arrow.down"
                                )
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .tint(isSavedUpToDate ? .green : .blue)

                            Button {
                                let ok = isSavedUpToDate || saveAsset()
                                if ok {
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
                if objectName.isEmpty {
                    switch snapshot.shape.detectedKind {
                    case .planar: objectName = "门 / 平面"
                    case .cylinder: objectName = "圆柱物体"
                    case .box, .auto: objectName = "柜体 / 家具"
                    case .freeform: objectName = "自由曲面物体"
                    }
                }
                capture.slotWidthMM = max(150, min(2200, (snapshot.shape.widthMeters * 1000.0) + 25.0))
            }
        }
    }

    @discardableResult
    private func saveAsset() -> Bool {
        let targetId = savedAssetId ?? UUID().uuidString
        let ok = capture.saveActiveObjectToLibrary(
            assetId: targetId,
            name: objectName,
            rigidity: rigidity,
            isReference: isReferenceItem,
            overridePrimitive: snapshot.primitive,
            overrideShape: snapshot.shape
        )
        if ok {
            savedAssetId = targetId
            savedName = objectName
            savedRigidity = rigidity
            savedIsReferenceItem = isReferenceItem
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

            // 1. Real scanned contour segments transformed into the exact same local fitted frame as the wireframe!
            if !contourSegments.isEmpty {
                let toFittedLocal: (SIMD3<Float>) -> SIMD3<Float>
                if shape.detectedKind == .planar {
                    let u = shape.planeAxisUWorld
                    let v = shape.planeAxisVWorld
                    let n = shape.planeNormalWorld
                    toFittedLocal = { p in
                        SIMD3<Float>(simd_dot(p, u), simd_dot(p, v), simd_dot(p, n))
                    }
                } else {
                    let c = Float(cos(-shape.yawRadians))
                    let s = Float(sin(-shape.yawRadians))
                    toFittedLocal = { p in
                        SIMD3<Float>(c * p.x + s * p.z, p.y, -s * p.x + c * p.z)
                    }
                }
                var contourPath = Path()
                for (a, b) in contourSegments {
                    contourPath.move(to: project(toFittedLocal(a)))
                    contourPath.addLine(to: project(toFittedLocal(b)))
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
