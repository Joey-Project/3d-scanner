import RoomTwinCore
import SwiftUI

/// S2 Interactive Room Layout, Inner/Outer Uncertainty Collision & Corridor L-Turn Moving-Path Workbench.
struct RoomLayoutWorkbenchView: View {
    let libraryAssets: [PersonalObjectAsset]

    @State private var roomDoc: RoomPlanDocument = RoomPlanDocument()
    @State private var selectedInstanceId: String?
    @State private var showOuterShells: Bool = true
    @State private var corridor1MM: Double = 1100
    @State private var corridor2MM: Double = 1000
    @State private var changeNotice: String?

    private let store: RoomSceneStore = {
        let docs =
            FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return RoomSceneStore(fileURL: docs.appendingPathComponent("RoomTwin/room_scene.cbor"))
    }()

    private var activeRoom: RoomShellRecord {
        roomDoc.rooms.first { $0.id == roomDoc.activeRoomId } ?? RoomShellRecord()
    }

    private var activeInstances: [RoomObjectInstance] {
        roomDoc.designLayouts.first { $0.id == roomDoc.activeLayoutId }?.instances ?? []
    }

    private var collisionMap: [String: InstanceCollisionReport] {
        LayoutCollisionEngine.evaluateRoomLayout(room: activeRoom, instances: activeInstances)
    }

    private var selectedInstance: RoomObjectInstance? {
        activeInstances.first { $0.id == selectedInstanceId }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Room shell dimensions + measured/design separation badge
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("虚拟房间排布（独立于实测世界）")
                        .font(.subheadline.bold())
                    Spacer()
                    Toggle("±2σ 误差壳", isOn: $showOuterShells)
                        .toggleStyle(.button)
                        .font(.caption2)
                }

                HStack(spacing: 10) {
                    Text(String(format: "房间宽 %.2fm", activeRoom.widthMeters))
                        .font(.caption2.monospaced())
                    Slider(
                        value: Binding(
                            get: { activeRoom.widthMeters },
                            set: { newVal in updateActiveRoom { $0.widthMeters = newVal } }
                        ),
                        in: 1.8...8.0,
                        step: 0.1
                    )
                }
                HStack(spacing: 10) {
                    Text(String(format: "房间深 %.2fm", activeRoom.depthMeters))
                        .font(.caption2.monospaced())
                    Slider(
                        value: Binding(
                            get: { activeRoom.depthMeters },
                            set: { newVal in updateActiveRoom { $0.depthMeters = newVal } }
                        ),
                        in: 2.0...9.0,
                        step: 0.1
                    )
                }
            }

            // Interactive 2D Top-Down Room Floorplan with Inner/Outer Bounds & Door Swing Sweep
            floorplanCanvas
                .frame(height: 240)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.12), lineWidth: 1))

            // Add scanned library assets into the room
            if libraryAssets.isEmpty {
                Text("物体库中还没有已扫描物体，可先扫码入库或添加演示家具测试排布。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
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
                        ForEach(libraryAssets) { asset in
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
            if let loaded = try? store.load() {
                roomDoc = loaded
                selectedInstanceId = activeInstances.first?.id
            }
        }
    }

    private var floorplanCanvas: some View {
        GeometryReader { geo in
            let pad: CGFloat = 18
            let scale = min(
                (geo.size.width - pad * 2) / max(1.0, activeRoom.widthMeters),
                (geo.size.height - pad * 2) / max(1.0, activeRoom.depthMeters)
            )
            let roomW = CGFloat(activeRoom.widthMeters) * scale
            let roomD = CGFloat(activeRoom.depthMeters) * scale
            let cx = geo.size.width * 0.5
            let cy = geo.size.height * 0.5

            ZStack {
                // Room walls
                Rectangle()
                    .stroke(Color.primary.opacity(0.65), lineWidth: 2)
                    .frame(width: roomW, height: roomD)
                    .position(x: cx, y: cy)

                // Furniture footprints
                ForEach(activeInstances) { item in
                    let report = collisionMap[item.id]
                    let color = statusColor(report?.status ?? .pass)
                    let isSel = (item.id == selectedInstanceId)
                    let itemW = max(14, CGFloat(item.widthMeters) * scale)
                    let itemD = max(14, CGFloat(item.depthMeters) * scale)
                    let outerPadW = CGFloat(2.0 * item.widthStdMeters) * scale
                    let outerPadD = CGFloat(2.0 * item.depthStdMeters) * scale
                    let swingPx = item.swingOpenEnabled ? CGFloat(item.swingClearanceMeters) * scale : 0
                    let px = cx + CGFloat(item.xMeters) * scale
                    let py = cy + CGFloat(item.zMeters) * scale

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
                                let nx = Double(value.location.x - cx) / Double(scale)
                                let nz = Double(value.location.y - cy) / Double(scale)
                                updateInstance(id: item.id) {
                                    $0.xMeters = nx
                                    $0.zMeters = nz
                                }
                            }
                    )
                }
            }
        }
    }

    private func selectedInstanceInspector(_ sel: RoomObjectInstance) -> some View {
        let report = collisionMap[sel.id]
        let turnCheck = LayoutCollisionEngine.evaluateCorridorLTurn(
            objectLengthMeters: max(sel.widthMeters, sel.depthMeters),
            objectLengthStdMeters: max(sel.widthStdMeters, sel.depthStdMeters),
            objectWidthMeters: min(sel.widthMeters, sel.depthMeters),
            objectWidthStdMeters: min(sel.widthStdMeters, sel.depthStdMeters),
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
        if let idx = roomDoc.rooms.firstIndex(where: { $0.id == roomDoc.activeRoomId }) {
            mutate(&roomDoc.rooms[idx])
            try? store.save(roomDoc)
        }
    }

    private func addInstance(_ inst: RoomObjectInstance) {
        if let idx = roomDoc.designLayouts.firstIndex(where: { $0.id == roomDoc.activeLayoutId }) {
            roomDoc.designLayouts[idx].instances.append(inst)
            selectedInstanceId = inst.id
            refreshLODs()
            try? store.save(roomDoc)
        }
    }

    private func updateInstance(id: String, _ mutate: (inout RoomObjectInstance) -> Void) {
        guard let lIdx = roomDoc.designLayouts.firstIndex(where: { $0.id == roomDoc.activeLayoutId }),
            let iIdx = roomDoc.designLayouts[lIdx].instances.firstIndex(where: { $0.id == id })
        else { return }
        mutate(&roomDoc.designLayouts[lIdx].instances[iIdx])
        refreshLODs()
        try? store.save(roomDoc)
    }

    private func removeInstance(id: String) {
        guard let lIdx = roomDoc.designLayouts.firstIndex(where: { $0.id == roomDoc.activeLayoutId }) else { return }
        roomDoc.designLayouts[lIdx].instances.removeAll { $0.id == id }
        selectedInstanceId = roomDoc.designLayouts[lIdx].instances.first?.id
        try? store.save(roomDoc)
    }

    private func refreshLODs() {
        guard let lIdx = roomDoc.designLayouts.firstIndex(where: { $0.id == roomDoc.activeLayoutId }) else { return }
        roomDoc.designLayouts[lIdx].instances = RoomLODManager.assignLODs(
            instances: roomDoc.designLayouts[lIdx].instances,
            activeFocusInstanceId: selectedInstanceId,
            activeRoomId: roomDoc.activeRoomId
        )
    }
}
