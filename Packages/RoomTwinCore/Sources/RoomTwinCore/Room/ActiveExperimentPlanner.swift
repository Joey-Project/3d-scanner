import Foundation

public enum PlannerActionKind: String, Codable, Sendable, Equatable {
    case confirmWallFlushOrBackFace
    case captureAdditionalViewpoint
    case applyRulerOrCardScale
    case enterManualDimension
    case inspectDoorSwingClearance
    case readyToComplete
}

public struct PlannerRecommendation: Sendable, Equatable, Identifiable {
    public var id: String { kind.rawValue }
    public var kind: PlannerActionKind
    public var title: String
    public var detail: String
    /// Expected risk-reduction-per-effort utility score (higher = do this first).
    public var utilityScore: Double
    public var targetFace: PrimitiveFace?
    public var targetAxis: Int?

    public init(
        kind: PlannerActionKind,
        title: String,
        detail: String,
        utilityScore: Double,
        targetFace: PrimitiveFace? = nil,
        targetAxis: Int? = nil
    ) {
        self.kind = kind
        self.title = title
        self.detail = detail
        self.utilityScore = utilityScore
        self.targetFace = targetFace
        self.targetAxis = targetAxis
    }
}

/// SPEC §6.2 Active Experiment Planner:
/// Ranks measurement / hypothesis actions by expected decision-risk reduction divided by user effort,
/// adapted to the user's MeasurementProfile (e.g. handheld-only vs ruler/card available).
public enum ActiveExperimentPlanner {
    public static func recommend(
        primitive: PrimitiveBoxState?,
        fittedShape: FittedShapeState?,
        fitDecision: FitDecisionStatus? = nil,
        targetToleranceMeters: Double = 0.010,
        userHasRulerOrCard: Bool = true,
        surfaceOpticalKind: SurfaceOpticalKind = .standard
    ) -> [PlannerRecommendation] {
        guard let prim = primitive, prim.initialized else {
            if surfaceOpticalKind.rejectsInteriorDepth {
                return [
                    PlannerRecommendation(
                        kind: .captureAdditionalViewpoint,
                        title: "\(surfaceOpticalKind.displayName)模式：请沿边框/窗框涂抹（已过滤镜后/窗外假深度）",
                        detail: "请优先涂抹镜框、窗框与边缘墙体，系统将自动滤除穿透深度并排除重定位锚点",
                        utilityScore: 100.0
                    )
                ]
            }
            return [
                PlannerRecommendation(
                    kind: .captureAdditionalViewpoint,
                    title: "按住画笔涂抹物体表面",
                    detail: "先将准星对准物体，按住涂抹覆盖主要可见面",
                    utilityScore: 100.0
                )
            ]
        }

        var candidates: [PlannerRecommendation] = []

        // 1. Highest priority: Blocked by unknown face (directly unlocks BlockedByUnknown decisions!)
        if prim.hasUnboundedUnknownFace {
            let unknownFace = prim.faces.first { $0.hypothesis == .unboundedUnknown }?.face ?? .backNegZ
            let boost = (fitDecision == .blockedByUnknown) ? 1.5 : 1.0
            candidates.append(
                PlannerRecommendation(
                    kind: .confirmWallFlushOrBackFace,
                    title: "先解除「\(unknownFace.displayName)」未知阻断",
                    detail: "侧身补拍该面，或在「补拍/未知面」里设为「贴墙齐平」或预留凸起",
                    utilityScore: 95.0 * boost,
                    targetFace: unknownFace
                )
            )
        }

        // 2. Planar single-face object (e.g. closed door): guide user cleanly instead of nagging for depth
        if let shape = fittedShape, shape.detectedKind == .planar, !shape.depthObserved {
            let maxPlanarStd = max(prim.widthStdMeters, prim.heightStdMeters)
            if maxPlanarStd > targetToleranceMeters {
                candidates.append(
                    PlannerRecommendation(
                        kind: userHasRulerOrCard ? .applyRulerOrCardScale : .enterManualDimension,
                        title: String(format: "平面尺寸误差 ±%.0fmm，建议标尺精校", maxPlanarStd * 1000.0),
                        detail: "放一张 A4 纸/银行卡自动对齐，或手量门宽一键将误差收窄至 ±1mm",
                        utilityScore: 78.0,
                        targetAxis: prim.widthStdMeters >= prim.heightStdMeters ? 0 : 1
                    )
                )
            }
            candidates.append(
                PlannerRecommendation(
                    kind: .readyToComplete,
                    title: "单面已完整（深度留空，未伪造）",
                    detail: "若只需门面/墙面宽高可直接点「完成」；需测门厚请开门补拍侧面",
                    utilityScore: 50.0
                )
            )
            return candidates.sorted { $0.utilityScore > $1.utilityScore }
        }

        // 3. Low baseline diversity (< 2 distinct view bins) -> quick sideways step gives big parallax win
        if prim.distinctViewBins < 2 {
            candidates.append(
                PlannerRecommendation(
                    kind: .captureAdditionalViewpoint,
                    title: "向左或右横移 30cm 补拍一个侧角",
                    detail: "当前仅 1 个视角，补拍侧面可立刻消除深度盲区并大幅收窄 ±2σ 误差带",
                    utilityScore: 86.0
                )
            )
        }

        // 4. Identify worst axis uncertainty vs target tolerance
        let axisStds: [(axis: Int, label: String, std: Double)] = [
            (0, "宽", prim.widthStdMeters),
            (1, "高", prim.heightStdMeters),
            (2, "深", prim.depthStdMeters),
        ]
        if let worst = axisStds.max(by: { $0.std < $1.std }), worst.std > targetToleranceMeters {
            let riskFactor = min(2.0, worst.std / max(0.002, targetToleranceMeters))
            let marginalBoost = (fitDecision == .marginalNeedsRemeasure) ? 1.4 : 1.0
            if userHasRulerOrCard {
                candidates.append(
                    PlannerRecommendation(
                        kind: .applyRulerOrCardScale,
                        title: String(format: "「%@」误差 ±%.0fmm 偏大，推荐用尺子/A4纸收窄", worst.label, worst.std * 1000.0),
                        detail: "在「尺子校准」里拍 A4 纸/银行卡或点尺子两端，1 秒内收窄至 ±1–2mm",
                        utilityScore: 68.0 * riskFactor * marginalBoost,
                        targetAxis: worst.axis
                    )
                )
            }
            candidates.append(
                PlannerRecommendation(
                    kind: .enterManualDimension,
                    title: String(format: "直接输入手量「%@」数值（±1mm）", worst.label),
                    detail: "用卷尺量取该边后填入，将自动通过因子图联动精修整机尺度",
                    utilityScore: 62.0 * riskFactor * marginalBoost,
                    targetAxis: worst.axis
                )
            )
        }

        // 5. Unobserved non-back face reminder
        if let missingFace = prim.faces.first(where: { $0.observability == .inferred && $0.face != .bottomNegY && $0.face != .backNegZ }) {
            candidates.append(
                PlannerRecommendation(
                    kind: .captureAdditionalViewpoint,
                    title: "建议补扫「\(missingFace.face.displayName)」提升几何可靠度",
                    detail: "该面目前为外推估计，绕到侧面涂抹 1 秒即可转为实测面",
                    utilityScore: 55.0,
                    targetFace: missingFace.face
                )
            )
        }

        if candidates.isEmpty {
            candidates.append(
                PlannerRecommendation(
                    kind: .readyToComplete,
                    title: "精度已达标，可以完成并加入房间 ✓",
                    detail: String(
                        format: "当前最差轴误差 ±%.1fmm（目标 ≤%.0fmm），可直接保存或导出 3D",
                        max(prim.widthStdMeters, max(prim.heightStdMeters, prim.depthStdMeters)) * 1000.0,
                        targetToleranceMeters * 1000.0
                    ),
                    utilityScore: 40.0
                )
            )
        }

        return candidates.sorted { $0.utilityScore > $1.utilityScore }
    }
}
