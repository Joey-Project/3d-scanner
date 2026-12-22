import RoomTwinCore
import SwiftUI

enum RoomWorkbenchMode: String, CaseIterable {
    case measured = "实测世界 (AR)"
    case design = "虚拟排布方案"
}

enum RoomViewportStyle: String, CaseIterable {
    case topDown2D = "2D 俯视"
    case perspective3D = "3D 透视"
}

/// S2 Interactive Room Layout, Real-World AR Shell Measurement, 3D Perspective Viewer,
/// Gravity-Aware Contact Placement, 3-Tier Relocalization & Corridor L-Turn Workbench.
struct RoomLayoutWorkbenchView: View {
    @ObservedObject var capture: ARKitCaptureController
    var onStartTier2PickInAR: () -> Void

    @State private var mode: RoomWorkbenchMode = .design
    @State private var viewportStyle: RoomViewportStyle = .perspective3D
    @State private var cutawayWalls3D: Bool = true
    @State private var reset3DCameraTrigger: Int = 0
    @State private var selectedInstanceId: String?
    @State private var showOuterShells: Bool = true
    @State private var corridor1MM: Double = 1100
    @State private var corridor2MM: Double = 1000
    @State private var changeNotice: String?
    @State private var exportedRoomOBJURL: URL?
    @State private var exportedRoomJSONURL: URL?

    private var activeRoom: RoomShellRecord {
        capture.roomDocument.rooms.first { $0.id == capture.roomDocument.activeRoomId } ?? RoomShellRecord()
    }

    private var activeInstances: [RoomObjectInstance] {
        switch mode {
        case .measured:
            return capture.roomDocument.measuredInstances.filter { $0.roomId == activeRoom.id }
        case .design:
            return (capture.roomDocument.designLayouts.first { $0.id == capture.roomDocument.activeLayoutId }?.instances ?? [])
                .filter { $0.roomId == activeRoom.id }
        }
    }

    private var collisionMap: [String: InstanceCollisionReport] {
        LayoutCollisionEngine.evaluateRoomLayout(room: activeRoom, instances: activeInstances)
    }

    private var selectedInstance: RoomObjectInstance? {
        activeInstances.first { $0.id == selectedInstanceId }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("工作模式", selection: $mode) {
                ForEach(RoomWorkbenchMode.allCases, id: \.self) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.segmented)

            if capture.roomDocument.rooms.count > 1 {
                HStack(spacing: 8) {
                    Text("当前房间 / 子图")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Picker(
                        "房间",
                        selection: Binding(
                            get: { capture.roomDocument.activeRoomId },
                            set: { capture.selectActiveRoom(id: $0) }
                        )
                    ) {
                        ForEach(capture.roomDocument.rooms) { r in
                            Text(r.name).tag(r.id)
                        }
                    }
                    .pickerStyle(.menu)
                    .font(.caption2.bold())
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Button {
                        changeNotice = capture.autoMeasureRoomShellFromLiDAR()
                    } label: {
                        Label("AR 自动测房壳", systemImage: "viewfinder.rectangular")
                    }
                    .buttonStyle(.borderedProminent)
                    .font(.caption2.bold())

                    Button("实测→虚拟排布") {
                        capture.syncMeasuredRoomToActiveDesignLayout()
                        mode = .design
                        changeNotice = "已将实测世界物体复制到虚拟排布方案（原实测坐标保持不动）"
                    }
                    .buttonStyle(.bordered)
                    .font(.caption2)

                    Spacer()
                    Toggle("AR同屏LOD1", isOn: $capture.showRoomContextOverlay)
                        .toggleStyle(.button)
                        .font(.caption2)
                }

                HStack(spacing: 6) {
                    Button("Tier1 自动重定位") {
                        capture.attemptRoomRelocalizationTier1()
                    }
                    .buttonStyle(.bordered)
                    .font(.caption2)

                    Button("Tier2 选2角点对齐") {
                        onStartTier2PickInAR()
                    }
                    .buttonStyle(.bordered)
                    .tint(.cyan)
                    .font(.caption2)

                    Spacer()
                    Toggle("±2σ 误差壳", isOn: $showOuterShells)
                        .toggleStyle(.button)
                        .font(.caption2)
                }

                if let reloc = capture.latestRelocalizationResult {
                    Text(reloc.reason)
                        .font(.caption2.monospaced())
                        .foregroundStyle(reloc.outcome == .tier3IndependentSubmap ? .orange : .green)
                }

                HStack(spacing: 10) {
                    Text(String(format: "房间宽 %.2fm", activeRoom.widthMeters))
                        .font(.caption2.monospaced())
                    Slider(
                        value: Binding(
                            get: { activeRoom.widthMeters },
                            set: { newVal in
                                updateActiveRoom { r in
                                    let oldW = max(0.2, r.widthMeters)
                                    let sx = newVal / oldW
                                    r.widthMeters = newVal
                                    if !r.footprintPolygon.isEmpty {
                                        let cx = r.footprintPolygon.reduce(0.0) { $0 + $1.x } / Double(r.footprintPolygon.count)
                                        for i in r.footprintPolygon.indices {
                                            r.footprintPolygon[i].x = cx + (r.footprintPolygon[i].x - cx) * sx
                                        }
                                        for i in r.openings.indices {
                                            r.openings[i].startX = cx + (r.openings[i].startX - cx) * sx
                                            r.openings[i].endX = cx + (r.openings[i].endX - cx) * sx
                                        }
                                    }
                                }
                            }
                        ),
                        in: 1.4...9.0,
                        step: 0.05
                    )
                }
                HStack(spacing: 10) {
                    Text(String(format: "房间深 %.2fm", activeRoom.depthMeters))
                        .font(.caption2.monospaced())
                    Slider(
                        value: Binding(
                            get: { activeRoom.depthMeters },
                            set: { newVal in
                                updateActiveRoom { r in
                                    let oldD = max(0.2, r.depthMeters)
                                    let sz = newVal / oldD
                                    r.depthMeters = newVal
                                    if !r.footprintPolygon.isEmpty {
                                        let cz = r.footprintPolygon.reduce(0.0) { $0 + $1.z } / Double(r.footprintPolygon.count)
                                        for i in r.footprintPolygon.indices {
                                            r.footprintPolygon[i].z = cz + (r.footprintPolygon[i].z - cz) * sz
                                        }
                                        for i in r.openings.indices {
                                            r.openings[i].startZ = cz + (r.openings[i].startZ - cz) * sz
                                            r.openings[i].endZ = cz + (r.openings[i].endZ - cz) * sz
                                        }
                                    }
                                }
                            }
                        ),
                        in: 1.4...10.0,
                        step: 0.05
                    )
                }
                HStack(spacing: 10) {
                    Text(String(format: "房间层高 %.2fm", activeRoom.heightMeters))
                        .font(.caption2.monospaced())
                    Slider(
                        value: Binding(
                            get: { activeRoom.heightMeters },
                            set: { newVal in
                                updateActiveRoom { $0.heightMeters = newVal }
                            }
                        ),
                        in: 2.0...4.5,
                        step: 0.05
                    )
                }
            }

            // 2D Top-Down vs 3D Perspective Viewport Switcher
            HStack(spacing: 8) {
                Picker("视图视角", selection: $viewportStyle) {
                    ForEach(RoomViewportStyle.allCases, id: \.self) { v in
                        Text(v.rawValue).tag(v)
                    }
                }
                .pickerStyle(.segmented)

                if viewportStyle == .perspective3D {
                    Toggle("剖切墙", isOn: $cutawayWalls3D)
                        .toggleStyle(.button)
                        .font(.caption2)
                    Button {
                        reset3DCameraTrigger += 1
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                    }
                    .buttonStyle(.bordered)
                    .font(.caption2)
                }
            }

            if viewportStyle == .perspective3D {
                ZStack(alignment: .bottomLeading) {
                    Room3DSceneView(
                        room: activeRoom,
                        instances: activeInstances,
                        collisionMap: collisionMap,
                        selectedInstanceId: selectedInstanceId,
                        cutawayWalls: cutawayWalls3D,
                        resetTrigger: reset3DCameraTrigger,
                        onSelectInstance: { id in
                            selectedInstanceId = id
                        }
                    )
                    Text("单指环绕 · 双指平移 · 捏合缩放 · 点击家具选中 · 双击复位")
                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.75))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.black.opacity(0.55), in: Capsule())
                        .padding(8)
                }
                .frame(height: 290)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.cyan.opacity(0.35), lineWidth: 1))
            } else {
                // Interactive 2D Top-Down Room Floorplan with Inner/Outer Bounds & Door Swing Sweep
                floorplanCanvas
                    .frame(height: 240)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.12), lineWidth: 1))
            }

            if mode == .design {
                if capture.libraryAssets.isEmpty {
                    Button("+ 添加演示鞋柜（1.2m × 0.38m，含开门扫掠）") {
                        let demo = RoomObjectInstance(
                            assetId: "demo-shoe-cabinet",
                            name: "鞋柜",
                            roomId: activeRoom.id,
                            rigidity: .articulated,
                            xMeters: 0,
                            zMeters: -activeRoom.depthMeters * 0.5 + 0.30,
                            widthMeters: 1.20,
                            heightMeters: 1.05,
                            depthMeters: 0.38,
                            widthStdMeters: 0.012,
                            heightStdMeters: 0.012,
                            depthStdMeters: 0.012,
                            swingClearanceMeters: 0.42,
                            swingOpenEnabled: true
                        )
                        addInstance(demo)
                    }
                    .font(.caption)
                    .buttonStyle(.borderedProminent)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(capture.libraryAssets) { asset in
                                Button("+ \(asset.name)") {
                                    let inst = RoomObjectInstance.from(asset: asset, roomId: activeRoom.id)
                                    addInstance(inst)
                                }
                                .font(.caption2)
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                }
            } else if activeInstances.isEmpty {
                Text("实测房间尚无物体：扫描完成一件物体后，勾选「加入当前房间」即可自动按真实 AR 坐标落位。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            // Export Full Room 3D (.obj) + Metrology JSON Report (cached off the 60Hz view body!)
            HStack(spacing: 8) {
                if let objURL = exportedRoomOBJURL {
                    ShareLink(item: objURL) {
                        Label("导出全屋 3D (.obj)", systemImage: "cube.transparent")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .font(.caption2.bold())
                }
                if let jsonURL = exportedRoomJSONURL {
                    ShareLink(item: jsonURL) {
                        Label("导出尺寸报告 (.json)", systemImage: "doc.text")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .font(.caption2.bold())
                }
            }

            // Selected furniture 4-DoF pose, door swing, rigidity & L-turn corridor check
            if let sel = selectedInstance {
                selectedInstanceInspector(sel)
            }

            if let notice = changeNotice {
                Text(notice)
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
        .onAppear {
            if selectedInstanceId == nil {
                selectedInstanceId = activeInstances.first?.id
            }
            refreshRoomExports()
        }
        .onChange(of: mode) { _, _ in
            refreshRoomExports()
        }
        .onChange(of: activeRoom) { _, _ in
            refreshRoomExports()
        }
        .onChange(of: activeInstances) { _, _ in
            refreshRoomExports()
        }
    }

    private var floorplanCanvas: some View {
        GeometryReader { geo in
            let pad: CGFloat = 20
            let poly = activeRoom.effectivePolygonXZ()
            let minX = poly.map(\.x).min() ?? (-activeRoom.widthMeters * 0.5)
            let maxX = poly.map(\.x).max() ?? (activeRoom.widthMeters * 0.5)
            let minZ = poly.map(\.y).min() ?? (-activeRoom.depthMeters * 0.5)
            let maxZ = poly.map(\.y).max() ?? (activeRoom.depthMeters * 0.5)
            let spanW = max(1.0, maxX - minX)
            let spanD = max(1.0, maxZ - minZ)
            let scale = min((geo.size.width - pad * 2) / spanW, (geo.size.height - pad * 2) / spanD)
            let midX = (minX + maxX) * 0.5
            let midZ = (minZ + maxZ) * 0.5
            let cx = geo.size.width * 0.5
            let cy = geo.size.height * 0.5

            let toCanvas: (Double, Double) -> CGPoint = { x, z in
                CGPoint(x: cx + CGFloat(x - midX) * scale, y: cy + CGFloat(z - midZ) * scale)
            }

            ZStack {
                // 1. Actual Non-Rectangular Polygon Room Footprint (L-shaped, U-shaped / 凹字形, or curved!)
                Path { path in
                    guard let first = poly.first else { return }
                    path.move(to: toCanvas(first.x, first.y))
                    for pt in poly.dropFirst() {
                        path.addLine(to: toCanvas(pt.x, pt.y))
                    }
                    path.closeSubpath()
                }
                .fill(Color.primary.opacity(0.05))
                .overlay(
                    Path { path in
                        guard let first = poly.first else { return }
                        path.move(to: toCanvas(first.x, first.y))
                        for pt in poly.dropFirst() {
                            path.addLine(to: toCanvas(pt.x, pt.y))
                        }
                        path.closeSubpath()
                    }
                    .stroke(Color.primary.opacity(0.75), style: StrokeStyle(lineWidth: 2.2, lineJoin: .round))
                )

                // 2. Architectural Doorway (gap + swing arc + label) & Window symbols on Top-Down Floorplan!
                ForEach(activeRoom.openings) { op in
                    let p0 = toCanvas(op.startX, op.startZ)
                    let p1 = toCanvas(op.endX, op.endZ)
                    let mid = CGPoint(x: (p0.x + p1.x) * 0.5, y: (p0.y + p1.y) * 0.5)
                    let dx = p1.x - p0.x
                    let dy = p1.y - p0.y
                    let segPx = hypot(dx, dy)
                    let ang = atan2(dy, dx)

                    ZStack {
                        // Opening threshold highlight
                        Path { p in
                            p.move(to: p0)
                            p.addLine(to: p1)
                        }
                        .stroke(
                            op.kind == .doorway ? Color.orange : Color.cyan,
                            style: StrokeStyle(lineWidth: op.kind == .doorway ? 4.0 : 3.5, lineCap: .round)
                        )

                        // Quarter-circle door leaf + swing arc for doorways
                        if op.kind == .doorway && segPx > 6 {
                            let leafEnd = CGPoint(x: p0.x - dy, y: p0.y + dx)
                            Path { p in
                                p.move(to: p0)
                                p.addLine(to: leafEnd)
                            }
                            .stroke(Color.orange.opacity(0.85), lineWidth: 1.8)

                            Path { p in
                                p.addArc(
                                    center: p0,
                                    radius: segPx,
                                    startAngle: .radians(Double(ang)),
                                    endAngle: .radians(Double(ang + .pi * 0.5)),
                                    clockwise: false
                                )
                            }
                            .stroke(Color.orange.opacity(0.70), style: StrokeStyle(lineWidth: 1.2, dash: [3, 2]))
                        }

                        Text(String(format: "%@ %.2fm", op.label, op.widthMeters))
                            .font(.system(size: 8, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(
                                (op.kind == .doorway ? Color.orange : Color.cyan).opacity(0.88),
                                in: Capsule()
                            )
                            .foregroundStyle(.black)
                            .position(x: mid.x, y: mid.y - 10)
                    }
                }

                // 3. Furniture footprints
                ForEach(activeInstances) { item in
                    let report = collisionMap[item.id]
                    let color = statusColor(report?.status ?? .pass)
                    let isSel = (item.id == selectedInstanceId)
                    let itemW = max(14, CGFloat(item.widthMeters) * scale)
                    let itemD = max(14, CGFloat(item.depthMeters) * scale)
                    let outerPadW = CGFloat(2.0 * item.widthStdMeters) * scale
                    let outerPadD = CGFloat(2.0 * item.depthStdMeters) * scale
                    let swingPx = item.swingOpenEnabled ? CGFloat(item.swingClearanceMeters) * scale : 0
                    let pos = toCanvas(item.xMeters, item.zMeters)
                    let px = pos.x
                    let py = pos.y

                    ZStack {
                        // Outer uncertainty shell (+2 sigma)
                        if showOuterShells {
                            Rectangle()
                                .stroke(color.opacity(0.65), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                                .frame(width: itemW + outerPadW * 2, height: itemD + outerPadD * 2)
                        }

                        // Articulated door / drawer swing sweep (+Z front)
                        if swingPx > 1 {
                            Rectangle()
                                .fill(Color.orange.opacity(0.18))
                                .overlay(
                                    Rectangle()
                                        .stroke(Color.orange.opacity(0.8), style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                                )
                                .frame(width: itemW, height: swingPx)
                                .offset(y: (itemD + swingPx) * 0.5)
                        }

                        // Guaranteed Inner Bound solid body
                        Rectangle()
                            .fill(color.opacity(isSel ? 0.45 : 0.28))
                            .overlay(
                                Rectangle()
                                    .stroke(isSel ? Color.white : color, lineWidth: isSel ? 2.5 : 1.5)
                            )
                            .frame(width: itemW, height: itemD)

                        Text(item.name)
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                    .rotationEffect(.radians(-item.yawRadians))
                    .position(x: px, y: py)
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                selectedInstanceId = item.id
                                let nx = Double(value.location.x - cx) / Double(scale) + midX
                                let nz = Double(value.location.y - cy) / Double(scale) + midZ
                                updateInstance(id: item.id) { inst in
                                    inst.xMeters = nx
                                    inst.zMeters = nz
                                    let grav = PlacementGravityEngine.resolveGravityElevation(
                                        for: inst,
                                        among: activeInstances,
                                        floorY: 0.0,
                                        ceilingY: activeRoom.heightMeters,
                                        mode: inst.contactMode,
                                        requestedElevationY: inst.yMeters
                                    )
                                    inst.yMeters = grav.yMeters
                                }
                            }
                    )
                }
            }
        }
    }

    private func refreshRoomExports() {
        exportedRoomOBJURL = capture.exportRoomOBJFile(useMeasured: mode == .measured)
        exportedRoomJSONURL = capture.exportRoomJSONReportFile(useMeasured: mode == .measured)
    }

    private func selectedInstanceInspector(_ sel: RoomObjectInstance) -> some View {
        let report = collisionMap[sel.id]
        let (objLen, objLenStd, objWid, objWidStd) =
            sel.widthMeters >= sel.depthMeters
            ? (sel.widthMeters, sel.widthStdMeters, sel.depthMeters, sel.depthStdMeters)
            : (sel.depthMeters, sel.depthStdMeters, sel.widthMeters, sel.widthStdMeters)
        let turnCheck = LayoutCollisionEngine.evaluateCorridorLTurn(
            objectLengthMeters: objLen,
            objectLengthStdMeters: objLenStd,
            objectWidthMeters: objWid,
            objectWidthStdMeters: objWidStd,
            corridor1Meters: corridor1MM / 1000.0,
            corridor2Meters: corridor2MM / 1000.0,
            hasUnboundedUnknownFace: sel.hasUnboundedUnknownFace
        )

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("已选：\(sel.name)")
                    .font(.caption.bold())
                Spacer()
                Text("LOD \(sel.focusLOD.rawValue)")
                    .font(.caption2.monospaced())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.thinMaterial, in: Capsule())
                Button(role: .destructive) {
                    removeInstance(id: sel.id)
                } label: {
                    Image(systemName: "trash")
                }
                .font(.caption)
            }

            if let report {
                Text(report.notes)
                    .font(.caption2.bold())
                    .foregroundStyle(statusColor(report.status))
            }

            // Real-time vertical height & ceiling clearance summary
            let topY = sel.yMeters + sel.heightMeters
            let headClearance = activeRoom.heightMeters - topY
            Text(
                String(
                    format: "高度：离地 %.2fm · 顶高 %.2fm / 层高 %.2fm（顶部余量 %+.2fm）",
                    sel.yMeters, topY, activeRoom.heightMeters, headClearance
                )
            )
            .font(.caption2.monospaced())
            .foregroundStyle(headClearance >= 0.02 ? .cyan : .red)

            // Gravity-Aware Contact Mode + Selectable Wall-Face Flush Snap + Stacking
            VStack(alignment: .leading, spacing: 6) {
                Picker(
                    "重力接触方式",
                    selection: Binding(
                        get: { sel.contactMode },
                        set: { newMode in
                            applyContactMode(newMode, to: sel.id)
                        }
                    )
                ) {
                    ForEach(PlacementContactMode.allCases, id: \.self) { cm in
                        Text(cm.displayName).tag(cm)
                    }
                }
                .pickerStyle(.segmented)

                HStack(spacing: 6) {
                    Button {
                        applyContactMode(.floorGravity, to: sel.id)
                    } label: {
                        Label("贴地", systemImage: "arrow.down.to.line")
                    }
                    .tint(.cyan)

                    Button {
                        snapInstanceToNearestWall(id: sel.id, face: sel.wallContactFace, keepOnFloor: sel.contactMode != .wallMounted)
                    } label: {
                        Label("贴最近墙", systemImage: "rectangle.righthalf.inset.filled")
                    }
                    .tint(.indigo)

                    Button {
                        let nextFace = sel.wallContactFace.nextClockwise
                        snapInstanceToNearestWall(id: sel.id, face: nextFace, keepOnFloor: sel.contactMode != .wallMounted)
                    } label: {
                        Text("换面:\(sel.wallContactFace.shortLabel)")
                    }
                    .tint(.blue)

                    Button {
                        applyContactMode(.stackOnSupport, to: sel.id)
                    } label: {
                        Label("叠放", systemImage: "square.stack.3d.up")
                    }
                    .tint(.teal)
                }
                .font(.caption2.bold())
                .buttonStyle(.borderedProminent)

                if sel.contactMode == .wallMounted {
                    let maxMountY = max(0.0, activeRoom.heightMeters - sel.heightMeters)
                    HStack(spacing: 8) {
                        Text(String(format: "挂装离地 %.2fm", sel.yMeters))
                            .font(.caption2.monospaced())
                        Slider(
                            value: Binding(
                                get: { min(maxMountY, max(0.0, sel.yMeters)) },
                                set: { newY in
                                    updateInstance(id: sel.id) { $0.yMeters = max(0.0, min(maxMountY, newY)) }
                                }
                            ),
                            in: 0.0...max(0.05, maxMountY),
                            step: 0.05
                        )
                    }
                }
            }

            HStack(spacing: 6) {
                Button("↺ 15°") { updateInstance(id: sel.id) { $0.yawRadians += .pi / 12.0 } }
                Button("↻ 15°") { updateInstance(id: sel.id) { $0.yawRadians -= .pi / 12.0 } }
                Button("90°") { updateInstance(id: sel.id) { $0.yawRadians += .pi / 2.0 } }
                Toggle(
                    "开门扫掠",
                    isOn: Binding(
                        get: { sel.swingOpenEnabled },
                        set: { on in
                            updateInstance(id: sel.id) {
                                $0.swingOpenEnabled = on
                                if on && $0.swingClearanceMeters < 0.05 { $0.swingClearanceMeters = 0.40 }
                            }
                        }
                    )
                )
                .toggleStyle(.button)
            }
            .font(.caption2)
            .buttonStyle(.bordered)

            // Rigidity classification (protects rigid localization anchor pool!)
            Picker(
                "定位锚点属性",
                selection: Binding(
                    get: { sel.rigidity },
                    set: { newRig in
                        updateInstance(id: sel.id) { $0.rigidity = newRig }
                        changeNotice =
                            newRig == .static
                            ? "\(sel.name) 已加入刚性静态重定位锚点池"
                            : "\(sel.name) 已标记为非刚性，自动隔离出房间重定位锚点池"
                    }
                )
            ) {
                Text("静态刚性").tag(ObjectRigidity.static)
                Text("可开合(隔离)").tag(ObjectRigidity.articulated)
                Text("软性(隔离)").tag(ObjectRigidity.soft)
            }
            .pickerStyle(.segmented)

            // Special optical surface tag (mirror / glass window excluded from rigid localization anchors!)
            Picker(
                "表面材质",
                selection: Binding(
                    get: { sel.surfaceOpticalKind },
                    set: { newOpt in
                        updateInstance(id: sel.id) { $0.surfaceOpticalKind = newOpt }
                        changeNotice =
                            newOpt.excludesFromRigidLocalization
                            ? "\(sel.name) 已标为「\(newOpt.displayName)」，已自动排除出重定位锚点池"
                            : "\(sel.name) 表面材质已更新为「\(newOpt.displayName)」"
                    }
                )
            ) {
                ForEach(SurfaceOpticalKind.allCases, id: \.self) { opt in
                    Text(opt.displayName).tag(opt)
                }
            }
            .pickerStyle(.segmented)

            Divider()

            // L-shaped hallway / doorway moving-path clearance test
            VStack(alignment: .leading, spacing: 4) {
                Text("搬运过 L 型走廊/门洞拐角验证")
                    .font(.caption.bold())
                HStack(spacing: 8) {
                    Text(String(format: "走廊1: %.0fmm", corridor1MM)).font(.caption2.monospaced())
                    Slider(value: $corridor1MM, in: 600...1800, step: 20)
                }
                HStack(spacing: 8) {
                    Text(String(format: "走廊2: %.0fmm", corridor2MM)).font(.caption2.monospaced())
                    Slider(value: $corridor2MM, in: 600...1800, step: 20)
                }
                Text(turnCheck.summaryText)
                    .font(.caption2.monospaced().bold())
                    .foregroundStyle(statusColor(turnCheck.status))
            }
        }
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
    }

    private func statusColor(_ status: FitDecisionStatus) -> Color {
        switch status {
        case .pass: return .green
        case .fail: return .red
        case .marginalNeedsRemeasure: return .orange
        case .blockedByUnknown: return .purple
        }
    }

    private func updateActiveRoom(_ mutate: (inout RoomShellRecord) -> Void) {
        if let idx = capture.roomDocument.rooms.firstIndex(where: { $0.id == capture.roomDocument.activeRoomId }) {
            mutate(&capture.roomDocument.rooms[idx])
            capture.saveRoomDocument()
        }
    }

    private func applyContactMode(_ newMode: PlacementContactMode, to instanceId: String) {
        guard let current = activeInstances.first(where: { $0.id == instanceId }) else { return }
        if newMode == .floorAndWallFlush || newMode == .wallMounted {
            snapInstanceToNearestWall(id: instanceId, face: current.wallContactFace, keepOnFloor: newMode == .floorAndWallFlush)
            return
        }
        let grav = PlacementGravityEngine.resolveGravityElevation(
            for: current,
            among: activeInstances,
            floorY: 0.0,
            ceilingY: activeRoom.heightMeters,
            mode: newMode,
            requestedElevationY: current.yMeters
        )
        updateInstance(id: instanceId) { inst in
            inst.contactMode = newMode
            inst.yMeters = grav.yMeters
        }
        changeNotice =
            grav.isStackedOnFurniture
            ? String(format: "「%@」已受重力落于「%@」顶面（离地 %.2fm）", current.name, grav.supportName, grav.yMeters)
            : "「\(current.name)」已重力贴地（离地 0.00m）"
    }

    private func snapInstanceToNearestWall(id instanceId: String, face: PlacementWallFace, keepOnFloor: Bool) {
        guard let current = activeInstances.first(where: { $0.id == instanceId }) else { return }
        guard
            let snap = PlacementGravityEngine.snapToNearestRoomWall(
                instance: current,
                room: activeRoom,
                wallFace: face,
                gapMeters: 0.005
            )
        else {
            changeNotice = "当前房间缺少可用墙段，请先测量房壳"
            return
        }
        let nextMode: PlacementContactMode = keepOnFloor ? .floorAndWallFlush : .wallMounted
        let maxMountY = max(0.0, activeRoom.heightMeters - current.heightMeters)
        let targetY = keepOnFloor ? 0.0 : max(0.0, min(maxMountY, current.yMeters > 0.02 ? current.yMeters : min(1.20, maxMountY)))
        updateInstance(id: instanceId) { inst in
            inst.contactMode = nextMode
            inst.wallContactFace = face
            inst.xMeters = snap.xMeters
            inst.zMeters = snap.zMeters
            inst.yawRadians = snap.yawRadians
            inst.yMeters = targetY
        }
        changeNotice =
            keepOnFloor
            ? "「\(current.name)」已贴地并「\(face.displayName)」对齐最近墙面 ✓"
            : String(format: "「%@」已「%@」挂装于墙面（离地 %.2fm）", current.name, face.displayName, targetY)
    }

    private func addInstance(_ inst: RoomObjectInstance) {
        if let idx = capture.roomDocument.designLayouts.firstIndex(where: { $0.id == capture.roomDocument.activeLayoutId }) {
            capture.roomDocument.designLayouts[idx].instances.append(inst)
            selectedInstanceId = inst.id
            refreshLODs()
            capture.saveRoomDocument()
        }
    }

    private func updateInstance(id: String, _ mutate: (inout RoomObjectInstance) -> Void) {
        switch mode {
        case .measured:
            guard let iIdx = capture.roomDocument.measuredInstances.firstIndex(where: { $0.id == id }) else { return }
            mutate(&capture.roomDocument.measuredInstances[iIdx])
        case .design:
            guard let lIdx = capture.roomDocument.designLayouts.firstIndex(where: { $0.id == capture.roomDocument.activeLayoutId }),
                let iIdx = capture.roomDocument.designLayouts[lIdx].instances.firstIndex(where: { $0.id == id })
            else { return }
            mutate(&capture.roomDocument.designLayouts[lIdx].instances[iIdx])
        }
        refreshLODs()
        capture.saveRoomDocument()
    }

    private func removeInstance(id: String) {
        switch mode {
        case .measured:
            capture.roomDocument.measuredInstances.removeAll { $0.id == id }
            selectedInstanceId = capture.roomDocument.measuredInstances.first?.id
        case .design:
            guard let lIdx = capture.roomDocument.designLayouts.firstIndex(where: { $0.id == capture.roomDocument.activeLayoutId }) else {
                return
            }
            capture.roomDocument.designLayouts[lIdx].instances.removeAll { $0.id == id }
            selectedInstanceId = capture.roomDocument.designLayouts[lIdx].instances.first?.id
        }
        capture.saveRoomDocument()
    }

    private func refreshLODs() {
        switch mode {
        case .measured:
            capture.roomDocument.measuredInstances = RoomLODManager.assignLODs(
                instances: capture.roomDocument.measuredInstances,
                activeFocusInstanceId: selectedInstanceId,
                activeRoomId: capture.roomDocument.activeRoomId
            )
        case .design:
            guard let lIdx = capture.roomDocument.designLayouts.firstIndex(where: { $0.id == capture.roomDocument.activeLayoutId }) else {
                return
            }
            capture.roomDocument.designLayouts[lIdx].instances = RoomLODManager.assignLODs(
                instances: capture.roomDocument.designLayouts[lIdx].instances,
                activeFocusInstanceId: selectedInstanceId,
                activeRoomId: capture.roomDocument.activeRoomId
            )
        }
    }
}
