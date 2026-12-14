#include "RoomTwinGeometryCxx.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <set>
#include <vector>

namespace roomtwin::geometry {

namespace {

constexpr double kEpsilon = 1e-12;
constexpr double kMaxManualTiltRadians = 0.3490658503988659; // +/- 20 degrees

Vec3d normalizeVec(Vec3d v) {
    const double n = std::sqrt(v.x * v.x + v.y * v.y + v.z * v.z);
    if (n < kEpsilon) {
        return {0.0, -1.0, 0.0};
    }
    return {v.x / n, v.y / n, v.z / n};
}

Quatd normalizeQuat(Quatd q) {
    const double n = std::sqrt(q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w);
    if (n < kEpsilon) {
        return {0.0, 0.0, 0.0, 1.0};
    }
    return {q.x / n, q.y / n, q.z / n, q.w / n};
}

Quatd multiplyQuat(Quatd a, Quatd b) {
    return normalizeQuat({a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y, a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
                          a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w,
                          a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z});
}

Quatd fromAxisAngle(Vec3d axis, double angleRadians) {
    const Vec3d u = normalizeVec(axis);
    const double half = 0.5 * angleRadians;
    const double s = std::sin(half);
    return normalizeQuat({u.x * s, u.y * s, u.z * s, std::cos(half)});
}

Quatd quaternionFromTwoUnitVectors(Vec3d from, Vec3d to) {
    const double dot = std::clamp(from.x * to.x + from.y * to.y + from.z * to.z, -1.0, 1.0);
    if (dot > 1.0 - 1e-10) {
        return {0.0, 0.0, 0.0, 1.0};
    }
    if (dot < -1.0 + 1e-10) {
        // 180-degree rotation around an orthogonal axis.
        Vec3d ortho = (std::abs(from.x) < 0.9) ? Vec3d{1.0, 0.0, 0.0} : Vec3d{0.0, 0.0, 1.0};
        Vec3d axis{from.y * ortho.z - from.z * ortho.y, from.z * ortho.x - from.x * ortho.z,
                   from.x * ortho.y - from.y * ortho.x};
        return fromAxisAngle(axis, M_PI);
    }
    Vec3d cross{from.y * to.z - from.z * to.y, from.z * to.x - from.x * to.z, from.x * to.y - from.y * to.x};
    return normalizeQuat({cross.x, cross.y, cross.z, 1.0 + dot});
}

double normalCdf(double z) {
    return 0.5 * std::erfc(-z / std::sqrt(2.0));
}

double quantileSorted(const std::vector<double>& sorted, double q) {
    if (sorted.empty())
        return 0.0;
    const double clamped = std::clamp(q, 0.0, 1.0);
    const double idx = clamped * static_cast<double>(sorted.size() - 1);
    const size_t lo = static_cast<size_t>(std::floor(idx));
    const size_t hi = static_cast<size_t>(std::ceil(idx));
    const double frac = idx - static_cast<double>(lo);
    return sorted[lo] * (1.0 - frac) + sorted[hi] * frac;
}

struct FaceAccumulator {
    FaceIndex index = FaceIndex::FrontPosZ;
    FaceObservabilityCode observability = FaceObservabilityCode::Inferred;
    FaceHypothesisCode hypothesis = FaceHypothesisCode::FlatDefault;
    double coordinate = 0.0;
    double information = 1.0 / (0.045 * 0.045); // prior std ~ 45mm
    double hypothesisOffset = 0.0;
    int32_t observationCount = 0;
    double minStdFloor = 0.0015; // LiDAR+RGB single-object floor without ruler

    double stdDev() const {
        const double raw = 1.0 / std::sqrt(std::max(information, 1e-6));
        return std::max(minStdFloor, raw);
    }

    FaceStateSnapshot snapshot() const {
        FaceStateSnapshot s{};
        s.face = index;
        s.observability = observability;
        s.hypothesis = hypothesis;
        s.coordinateMeters = coordinate;
        s.stdDevMeters = stdDev();
        s.hypothesisOffsetMeters = hypothesisOffset;
        s.observationCount = observationCount;
        return s;
    }
};

} // namespace

struct RoomTwinEngineFacade::Impl {
    GravityCorrectionState gravity{};

    bool primitiveInitialized = false;
    Vec3d anchorOriginWorld{};
    double yawRadians = 0.0;
    std::array<FaceAccumulator, 6> faces{};
    int32_t fusedFrameCount = 0;
    std::set<int32_t> visitedViewBins{};
    double appliedScaleFactor = 1.0;
    int32_t scaleProvenanceHash = 0;
    std::set<int32_t> appliedScaleProvenances{};

    Impl() {
        resetPrimitive();
    }

    void resetPrimitive() {
        primitiveInitialized = false;
        anchorOriginWorld = {0.0, 0.0, 0.0};
        yawRadians = 0.0;
        fusedFrameCount = 0;
        visitedViewBins.clear();
        appliedScaleFactor = 1.0;
        scaleProvenanceHash = 0;
        appliedScaleProvenances.clear();
        for (int i = 0; i < 6; ++i) {
            faces[i] = FaceAccumulator{};
            faces[i].index = static_cast<FaceIndex>(i);
            faces[i].observability = FaceObservabilityCode::Inferred;
            faces[i].hypothesis = FaceHypothesisCode::FlatDefault;
            faces[i].information = 1.0 / (0.045 * 0.045);
        }
    }

    Vec3d worldToLocal(Vec3d wp) const {
        const double dx = wp.x - anchorOriginWorld.x;
        const double dy = wp.y - anchorOriginWorld.y;
        const double dz = wp.z - anchorOriginWorld.z;
        const double c = std::cos(-yawRadians);
        const double s = std::sin(-yawRadians);
        return {c * dx + s * dz, dy, -s * dx + c * dz};
    }

    Vec3d localToWorldOffset(Vec3d lp) const {
        const double c = std::cos(yawRadians);
        const double s = std::sin(yawRadians);
        return {c * lp.x + s * lp.z, lp.y, -s * lp.x + c * lp.z};
    }

    PrimitiveBoxSnapshot buildSnapshot() const {
        PrimitiveBoxSnapshot out{};
        out.initialized = primitiveInitialized;
        if (!primitiveInitialized) {
            return out;
        }

        const double xMax = faces[0].coordinate + faces[0].hypothesisOffset;
        const double xMin = faces[1].coordinate - faces[1].hypothesisOffset;
        const double yMax = faces[2].coordinate + faces[2].hypothesisOffset;
        const double yMin = faces[3].coordinate - faces[3].hypothesisOffset;
        const double zMax = faces[4].coordinate + faces[4].hypothesisOffset;
        const double zMin = faces[5].coordinate - faces[5].hypothesisOffset;

        const Vec3d localCenter{0.5 * (xMin + xMax), 0.5 * (yMin + yMax), 0.5 * (zMin + zMax)};
        const Vec3d worldOffset = localToWorldOffset(localCenter);
        out.centerWorld = {anchorOriginWorld.x + worldOffset.x, anchorOriginWorld.y + worldOffset.y,
                           anchorOriginWorld.z + worldOffset.z};
        out.yawRadians = yawRadians;
        out.widthMeters = std::max(0.02, xMax - xMin);
        out.heightMeters = std::max(0.02, yMax - yMin);
        out.depthMeters = std::max(0.02, zMax - zMin);

        // Combine opposing face uncertainties into axis dimension stdDev.
        const double sR = faces[0].stdDev();
        const double sL = faces[1].stdDev();
        const double sT = faces[2].stdDev();
        const double sB = faces[3].stdDev();
        const double sF = faces[4].stdDev();
        const double sK = faces[5].stdDev();
        out.widthStdMeters = std::sqrt(sR * sR + sL * sL);
        out.heightStdMeters = std::sqrt(sT * sT + sB * sB);
        out.depthStdMeters = std::sqrt(sF * sF + sK * sK);

        out.fusedFrameCount = fusedFrameCount;
        out.distinctViewBins = static_cast<int32_t>(visitedViewBins.size());
        out.appliedScaleFactor = appliedScaleFactor;
        out.scaleProvenanceHash = scaleProvenanceHash;

        bool hasUnknown = false;
        for (const auto& f : faces) {
            if (f.hypothesis == FaceHypothesisCode::UnboundedUnknown ||
                f.observability == FaceObservabilityCode::Unknown) {
                hasUnknown = true;
            }
        }
        out.hasUnboundedUnknownFace = hasUnknown;

        out.faceRight = faces[0].snapshot();
        out.faceLeft = faces[1].snapshot();
        out.faceTop = faces[2].snapshot();
        out.faceBottom = faces[3].snapshot();
        out.faceFront = faces[4].snapshot();
        out.faceBack = faces[5].snapshot();
        return out;
    }
};

RoomTwinEngineFacade::RoomTwinEngineFacade() : impl_(std::make_shared<Impl>()) {}
RoomTwinEngineFacade::~RoomTwinEngineFacade() = default;

RoomTwinEngineFacade RoomTwinEngineFacade::create() {
    return RoomTwinEngineFacade{};
}

void RoomTwinEngineFacade::setGravityCorrectionMode(bool enabled) {
    impl_->gravity.correctionModeEnabled = enabled;
}

bool RoomTwinEngineFacade::isGravityCorrectionModeEnabled() const {
    return impl_->gravity.correctionModeEnabled;
}

void RoomTwinEngineFacade::setGravityManualOffsets(double pitchOffsetRadians, double rollOffsetRadians) {
    impl_->gravity.pitchOffsetRadians = std::clamp(pitchOffsetRadians, -kMaxManualTiltRadians, kMaxManualTiltRadians);
    impl_->gravity.rollOffsetRadians = std::clamp(rollOffsetRadians, -kMaxManualTiltRadians, kMaxManualTiltRadians);
}

void RoomTwinEngineFacade::applyGravityManualDelta(double deltaPitchRadians, double deltaRollRadians) {
    if (!impl_->gravity.correctionModeEnabled) {
        return;
    }
    setGravityManualOffsets(impl_->gravity.pitchOffsetRadians + deltaPitchRadians,
                            impl_->gravity.rollOffsetRadians + deltaRollRadians);
}

void RoomTwinEngineFacade::resetGravityOffsets() {
    impl_->gravity.pitchOffsetRadians = 0.0;
    impl_->gravity.rollOffsetRadians = 0.0;
}

GravityCorrectionState RoomTwinEngineFacade::gravityState() const {
    return impl_->gravity;
}

Quatd RoomTwinEngineFacade::computeLevelingQuaternion(Vec3d measuredGravityDown) const {
    const Vec3d down = normalizeVec(measuredGravityDown);
    const Vec3d canonicalDown{0.0, -1.0, 0.0};
    const Quatd baseLevel = quaternionFromTwoUnitVectors(down, canonicalDown);

    const Quatd manualPitch = fromAxisAngle({1.0, 0.0, 0.0}, impl_->gravity.pitchOffsetRadians);
    const Quatd manualRoll = fromAxisAngle({0.0, 0.0, 1.0}, impl_->gravity.rollOffsetRadians);
    return multiplyQuat(multiplyQuat(manualRoll, manualPitch), baseLevel);
}

Pose4DoF RoomTwinEngineFacade::projectTo4DoF(Vec3d position, Quatd orientation) const {
    const Quatd q = normalizeQuat(orientation);
    // Right-handed Y-up yaw extraction from forward (-Z) projected onto XZ plane.
    const double fx = -2.0 * (q.x * q.z + q.w * q.y);
    const double fz = -(1.0 - 2.0 * (q.x * q.x + q.y * q.y));
    const double yaw = std::atan2(-fx, -fz);
    return {position.x, position.y, position.z, yaw};
}

FitAssessment RoomTwinEngineFacade::evaluateClearance1D(double slotWidthMeters, double slotStdMeters,
                                                        double objectWidthMeters, double objectStdMeters,
                                                        double covarianceMetersSq, double requiredMarginMeters,
                                                        bool hasUnboundedUnknownSurface,
                                                        double passThresholdProbability) const {
    FitAssessment out{};
    const double clearance = slotWidthMeters - objectWidthMeters - requiredMarginMeters;
    const double varSlot = std::max(0.0, slotStdMeters * slotStdMeters);
    const double varObj = std::max(0.0, objectStdMeters * objectStdMeters);
    // Clamp covariance to Cauchy-Schwarz bound for numerical safety.
    const double maxCov = std::sqrt(varSlot * varObj);
    const double clampedCov = std::clamp(covarianceMetersSq, -maxCov, maxCov);
    const double totalVar = std::max(0.0, varSlot + varObj - 2.0 * clampedCov);
    const double stdDev = std::sqrt(totalVar);

    out.expectedClearanceMeters = clearance;
    out.clearanceStdDevMeters = stdDev;
    const double varSum = varSlot + varObj;
    out.dominantVarianceShareSlot = (varSum > kEpsilon) ? (varSlot / varSum) : 0.5;

    if (hasUnboundedUnknownSurface) {
        out.decision = FitDecisionCode::BlockedByUnknown;
        out.passProbability = 0.0;
        return out;
    }

    const double threshold = std::clamp(passThresholdProbability, 0.5, 0.9999);
    const double failThreshold = 1.0 - threshold;

    if (stdDev < 1e-9) {
        out.passProbability = (clearance >= 0.0) ? 1.0 : 0.0;
    } else {
        out.passProbability = normalCdf(clearance / stdDev);
    }

    if (out.passProbability >= threshold) {
        out.decision = FitDecisionCode::Pass;
    } else if (out.passProbability <= failThreshold) {
        out.decision = FitDecisionCode::Fail;
    } else {
        out.decision = FitDecisionCode::MarginalNeedsRemeasure;
    }
    return out;
}

void RoomTwinEngineFacade::resetActivePrimitive() {
    impl_->resetPrimitive();
}

void RoomTwinEngineFacade::initializeActivePrimitive(Vec3d centerWorld, double yawRadians, Vec3d initialExtentsMeters) {
    impl_->resetPrimitive();
    impl_->primitiveInitialized = true;
    impl_->anchorOriginWorld = centerWorld;
    impl_->yawRadians = yawRadians;

    const double hx = std::max(0.03, 0.5 * initialExtentsMeters.x);
    const double hy = std::max(0.03, 0.5 * initialExtentsMeters.y);
    const double hz = std::max(0.03, 0.5 * initialExtentsMeters.z);

    impl_->faces[0].coordinate = hx;
    impl_->faces[1].coordinate = -hx;
    impl_->faces[2].coordinate = hy;
    impl_->faces[3].coordinate = -hy;
    impl_->faces[4].coordinate = hz;
    impl_->faces[5].coordinate = -hz;
    // Mark back and bottom initially Inferred (classic cabinet against wall on floor).
    impl_->faces[5].observability = FaceObservabilityCode::Inferred;
    impl_->faces[3].observability = FaceObservabilityCode::Inferred;
}

PrimitiveBoxSnapshot RoomTwinEngineFacade::ingestDepthPoints(const Vec3d* worldPoints, int32_t pointCount,
                                                             Vec3d cameraWorldPos, double depthNoiseMeters) {
    if (!worldPoints || pointCount < 16) {
        return impl_->buildSnapshot();
    }

    const double clampedNoise = std::clamp(depthNoiseMeters, 0.003, 0.08);

    // Auto-initialize primitive from first Focus-ROI point batch using 2D XZ PCA so
    // the fitted box aligns with the real object's walls even from oblique camera angles.
    if (!impl_->primitiveInitialized) {
        double sx = 0.0, sy = 0.0, sz = 0.0;
        for (int32_t i = 0; i < pointCount; ++i) {
            sx += worldPoints[i].x;
            sy += worldPoints[i].y;
            sz += worldPoints[i].z;
        }
        const double invN = 1.0 / static_cast<double>(pointCount);
        const Vec3d centroid{sx * invN, sy * invN, sz * invN};

        // 2x2 XZ covariance to find principal horizontal axis.
        double cxx = 0.0, czz = 0.0, cxz = 0.0;
        for (int32_t i = 0; i < pointCount; ++i) {
            const double dx = worldPoints[i].x - centroid.x;
            const double dz = worldPoints[i].z - centroid.z;
            cxx += dx * dx;
            czz += dz * dz;
            cxz += dx * dz;
        }
        const double vx = cameraWorldPos.x - centroid.x;
        const double vz = cameraWorldPos.z - centroid.z;
        double yaw = std::atan2(vx, vz);

        const double anisotropy = std::hypot(cxx - czz, 2.0 * cxz);
        if (anisotropy > 1e-4 * (cxx + czz + 1e-9)) {
            // Major axis angle in XZ; local +X aligns with major axis, local +Z perpendicular.
            const double majorAngle = 0.5 * std::atan2(2.0 * cxz, cxx - czz);
            // Candidate yaw orientations (4-fold symmetry) — pick the one whose local +Z faces camera.
            const double baseYaw = -majorAngle;
            double bestDot = -2.0;
            for (int k = 0; k < 4; ++k) {
                const double cand = baseYaw + k * (0.5 * M_PI);
                // Local +Z in world coords is (sin(cand), 0, cos(cand))
                const double dotCam = std::sin(cand) * vx + std::cos(cand) * vz;
                if (dotCam > bestDot) {
                    bestDot = dotCam;
                    yaw = cand;
                }
            }
        }
        initializeActivePrimitive(centroid, yaw, {0.4, 0.4, 0.4});
    }

    std::vector<double> xs, ys, zs;
    xs.reserve(static_cast<size_t>(pointCount));
    ys.reserve(static_cast<size_t>(pointCount));
    zs.reserve(static_cast<size_t>(pointCount));

    // Reject wild background points far outside current box envelope (unless first frame).
    const double curXMax = impl_->faces[0].coordinate;
    const double curXMin = impl_->faces[1].coordinate;
    const double curYMax = impl_->faces[2].coordinate;
    const double curYMin = impl_->faces[3].coordinate;
    const double curZMax = impl_->faces[4].coordinate;
    const double curZMin = impl_->faces[5].coordinate;
    const double gateMargin = (impl_->fusedFrameCount == 0) ? 1.5 : 0.25;

    for (int32_t i = 0; i < pointCount; ++i) {
        const Vec3d lp = impl_->worldToLocal(worldPoints[i]);
        if (impl_->fusedFrameCount > 0) {
            if (lp.x < curXMin - gateMargin || lp.x > curXMax + gateMargin || lp.y < curYMin - gateMargin ||
                lp.y > curYMax + gateMargin || lp.z < curZMin - gateMargin || lp.z > curZMax + gateMargin) {
                continue;
            }
        }
        xs.push_back(lp.x);
        ys.push_back(lp.y);
        zs.push_back(lp.z);
    }

    if (xs.size() < 12) {
        return impl_->buildSnapshot();
    }

    std::sort(xs.begin(), xs.end());
    std::sort(ys.begin(), ys.end());
    std::sort(zs.begin(), zs.end());

    // Robust 5%..95% quantiles resist edge bleeding on LiDAR depth maps.
    const double obsXMin = quantileSorted(xs, 0.05);
    const double obsXMax = quantileSorted(xs, 0.95);
    const double obsYMin = quantileSorted(ys, 0.05);
    const double obsYMax = quantileSorted(ys, 0.95);
    const double obsZMin = quantileSorted(zs, 0.05);
    const double obsZMax = quantileSorted(zs, 0.95);

    const Vec3d camLocal = impl_->worldToLocal(cameraWorldPos);
    const Vec3d boxCenterLocal{0.5 * (curXMin + curXMax), 0.5 * (curYMin + curYMax), 0.5 * (curZMin + curZMax)};
    const Vec3d viewDir =
        normalizeVec({camLocal.x - boxCenterLocal.x, camLocal.y - boxCenterLocal.y, camLocal.z - boxCenterLocal.z});

    // Quantize camera viewpoint into 24-degree azimuth x 3 elevation bins to avoid fake variance collapse from
    // stationary frames.
    const int32_t azBin = static_cast<int32_t>(std::floor((std::atan2(viewDir.x, viewDir.z) + M_PI) / (M_PI / 7.5)));
    const int32_t elBin = (viewDir.y > 0.35) ? 2 : ((viewDir.y < -0.35) ? 0 : 1);
    const int32_t viewKey = azBin * 4 + elBin;
    const bool isNovelView = impl_->visitedViewBins.insert(viewKey).second;
    const double viewWeightScale = isNovelView ? 1.0 : 0.18;

    const std::array<Vec3d, 6> normals{
        {{1.0, 0.0, 0.0}, {-1.0, 0.0, 0.0}, {0.0, 1.0, 0.0}, {0.0, -1.0, 0.0}, {0.0, 0.0, 1.0}, {0.0, 0.0, -1.0}}};
    const std::array<double, 6> observedCoords{{obsXMax, obsXMin, obsYMax, obsYMin, obsZMax, obsZMin}};

    const bool isFirstFrame = (impl_->fusedFrameCount == 0);
    for (int i = 0; i < 6; ++i) {
        auto& f = impl_->faces[i];
        // Never overwrite an authoritative manual ruler measurement with noisier LiDAR frames.
        if (f.observability == FaceObservabilityCode::UserMeasured) {
            continue;
        }
        const double facingDot = viewDir.x * normals[i].x + viewDir.y * normals[i].y + viewDir.z * normals[i].z;
        const bool visible = facingDot > 0.22;

        if (isFirstFrame) {
            f.coordinate = observedCoords[i];
            if (visible) {
                f.observability = FaceObservabilityCode::Observed;
                f.information = 1.0 / (clampedNoise * clampedNoise);
                f.observationCount = 1;
            } else {
                // Non-visible face stays Inferred with conservative uncertainty.
                f.observability = FaceObservabilityCode::Inferred;
                f.information = 1.0 / (0.045 * 0.045);
                f.observationCount = 0;
            }
        } else if (visible) {
            const double obsInfo = (viewWeightScale * std::max(0.35, facingDot)) / (clampedNoise * clampedNoise);
            if (f.observability != FaceObservabilityCode::Observed) {
                // Transition from Inferred/Unknown to Observed on first direct view!
                f.observability = FaceObservabilityCode::Observed;
                f.hypothesis = FaceHypothesisCode::FlatDefault;
                f.hypothesisOffset = 0.0;
                f.coordinate = observedCoords[i];
                f.information = obsInfo;
            } else {
                const double totalInfo = f.information + obsInfo;
                f.coordinate = (f.coordinate * f.information + observedCoords[i] * obsInfo) / totalInfo;
                f.information = totalInfo;
            }
            f.observationCount += 1;
        }
    }

    impl_->fusedFrameCount += 1;
    return impl_->buildSnapshot();
}

PrimitiveBoxSnapshot RoomTwinEngineFacade::applyManualDimension(int32_t axis, double measuredMeters,
                                                                double instrumentStdMeters) {
    if (!impl_->primitiveInitialized || measuredMeters <= 0.01) {
        return impl_->buildSnapshot();
    }
    const int a = std::clamp(axis, 0, 2);
    auto& posFace = impl_->faces[a * 2];
    auto& negFace = impl_->faces[a * 2 + 1];

    const double center = 0.5 * (posFace.coordinate + negFace.coordinate);
    const double half = 0.5 * measuredMeters;
    posFace.coordinate = center + half;
    negFace.coordinate = center - half;

    const double stdEach = std::max(0.0002, instrumentStdMeters / std::sqrt(2.0));
    const double infoEach = 1.0 / (stdEach * stdEach);
    posFace.information = std::max(posFace.information, infoEach);
    negFace.information = std::max(negFace.information, infoEach);
    posFace.minStdFloor = std::min(posFace.minStdFloor, stdEach);
    negFace.minStdFloor = std::min(negFace.minStdFloor, stdEach);
    posFace.observability = FaceObservabilityCode::UserMeasured;
    negFace.observability = FaceObservabilityCode::UserMeasured;
    return impl_->buildSnapshot();
}

PrimitiveBoxSnapshot RoomTwinEngineFacade::setFaceHypothesis(FaceIndex face, FaceHypothesisCode hypothesis,
                                                             double offsetMeters) {
    if (!impl_->primitiveInitialized) {
        return impl_->buildSnapshot();
    }
    const int idx = std::clamp(static_cast<int>(face), 0, 5);
    auto& f = impl_->faces[idx];
    f.hypothesis = hypothesis;
    switch (hypothesis) {
    case FaceHypothesisCode::FlatDefault:
        f.hypothesisOffset = 0.0;
        if (f.observability == FaceObservabilityCode::Unknown ||
            f.observability == FaceObservabilityCode::UserAssumed) {
            f.observability = FaceObservabilityCode::Inferred;
        }
        break;
    case FaceHypothesisCode::Recessed:
        f.hypothesisOffset = -std::abs(offsetMeters);
        f.observability = FaceObservabilityCode::UserAssumed;
        break;
    case FaceHypothesisCode::Protruding:
        f.hypothesisOffset = std::abs(offsetMeters);
        f.observability = FaceObservabilityCode::UserAssumed;
        break;
    case FaceHypothesisCode::UnboundedUnknown:
        f.hypothesisOffset = 0.0;
        f.observability = FaceObservabilityCode::Unknown;
        break;
    }
    return impl_->buildSnapshot();
}

PrimitiveBoxSnapshot RoomTwinEngineFacade::trimFace(FaceIndex face, double deltaMeters) {
    if (!impl_->primitiveInitialized) {
        return impl_->buildSnapshot();
    }
    const int idx = std::clamp(static_cast<int>(face), 0, 5);
    const int pairIdx = (idx % 2 == 0) ? (idx + 1) : (idx - 1);
    auto& f = impl_->faces[idx];
    const auto& opp = impl_->faces[pairIdx];

    // Positive delta expands outward; negative delta trims inward while preserving >= 3cm thickness.
    const double sign = (idx % 2 == 0) ? 1.0 : -1.0;
    const double proposed = f.coordinate + sign * deltaMeters;
    if (idx % 2 == 0) {
        f.coordinate = std::max(opp.coordinate + 0.03, proposed);
    } else {
        f.coordinate = std::min(opp.coordinate - 0.03, proposed);
    }
    return impl_->buildSnapshot();
}

PrimitiveBoxSnapshot RoomTwinEngineFacade::applyScaleCalibration(double scaleFactor, double relativeScaleStd,
                                                                 int32_t provenanceRootHash) {
    if (!impl_->primitiveInitialized) {
        return impl_->buildSnapshot();
    }
    const double s = std::clamp(scaleFactor, 0.70, 1.40);
    const double relStd = std::clamp(relativeScaleStd, 0.0005, 0.05);

    // Scale all three axes around the current local box center.
    for (int axis = 0; axis < 3; ++axis) {
        auto& posF = impl_->faces[axis * 2];
        auto& negF = impl_->faces[axis * 2 + 1];
        const double center = 0.5 * (posF.coordinate + negF.coordinate);
        const double half = std::max(0.015, 0.5 * (posF.coordinate - negF.coordinate) * s);
        posF.coordinate = center + half;
        negF.coordinate = center - half;
    }

    impl_->appliedScaleFactor *= s;
    impl_->scaleProvenanceHash = provenanceRootHash;

    // Provenance check: only tighten global scale information once per independent physical reference root.
    const bool isIndependentSource =
        (provenanceRootHash == 0) || impl_->appliedScaleProvenances.insert(provenanceRootHash).second;
    if (isIndependentSource) {
        for (int axis = 0; axis < 3; ++axis) {
            auto& posF = impl_->faces[axis * 2];
            auto& negF = impl_->faces[axis * 2 + 1];
            const double span = std::max(0.03, posF.coordinate - negF.coordinate);
            const double rulerAxisStd = std::max(0.001, span * relStd);
            const double faceScaleInfo = 1.0 / ((rulerAxisStd / std::sqrt(2.0)) * (rulerAxisStd / std::sqrt(2.0)));
            // Blend into observed faces without erasing unobserved/unknown face uncertainty.
            if (posF.observability == FaceObservabilityCode::Observed) {
                posF.information = std::min(faceScaleInfo, posF.information * 2.2 + 0.35 * faceScaleInfo);
                posF.minStdFloor = std::min(posF.minStdFloor, std::max(0.0008, rulerAxisStd * 0.5));
            }
            if (negF.observability == FaceObservabilityCode::Observed) {
                negF.information = std::min(faceScaleInfo, negF.information * 2.2 + 0.35 * faceScaleInfo);
                negF.minStdFloor = std::min(negF.minStdFloor, std::max(0.0008, rulerAxisStd * 0.5));
            }
        }
    }
    return impl_->buildSnapshot();
}

PrimitiveBoxSnapshot RoomTwinEngineFacade::shiftPrimitive4DoF(double deltaXWorld, double deltaYWorld,
                                                              double deltaZWorld, double deltaYawRadians) {
    if (!impl_->primitiveInitialized) {
        return impl_->buildSnapshot();
    }
    // Re-center local plane coordinates around the current box center so Yaw rotates in-place.
    const double cx = 0.5 * (impl_->faces[0].coordinate + impl_->faces[1].coordinate);
    const double cy = 0.5 * (impl_->faces[2].coordinate + impl_->faces[3].coordinate);
    const double cz = 0.5 * (impl_->faces[4].coordinate + impl_->faces[5].coordinate);
    const Vec3d worldCenterOffset = impl_->localToWorldOffset({cx, cy, cz});
    impl_->anchorOriginWorld.x += worldCenterOffset.x + deltaXWorld;
    impl_->anchorOriginWorld.y += worldCenterOffset.y + deltaYWorld;
    impl_->anchorOriginWorld.z += worldCenterOffset.z + deltaZWorld;
    impl_->faces[0].coordinate -= cx;
    impl_->faces[1].coordinate -= cx;
    impl_->faces[2].coordinate -= cy;
    impl_->faces[3].coordinate -= cy;
    impl_->faces[4].coordinate -= cz;
    impl_->faces[5].coordinate -= cz;

    impl_->yawRadians += deltaYawRadians;
    return impl_->buildSnapshot();
}

FlatnessAssessment RoomTwinEngineFacade::evaluateFaceFlatness(FaceIndex face, const Vec3d* worldPoints,
                                                              int32_t pointCount) const {
    FlatnessAssessment out{};
    if (!impl_->primitiveInitialized || !worldPoints || pointCount <= 0) {
        return out;
    }
    const int idx = std::clamp(static_cast<int>(face), 0, 5);
    const double xMax = impl_->faces[0].coordinate;
    const double xMin = impl_->faces[1].coordinate;
    const double yMax = impl_->faces[2].coordinate;
    const double yMin = impl_->faces[3].coordinate;
    const double zMax = impl_->faces[4].coordinate;
    const double zMin = impl_->faces[5].coordinate;
    const double planeCoord = impl_->faces[idx].coordinate;

    double sumSq = 0.0;
    double maxProtrusion = 0.0;
    double maxRecess = 0.0;
    int32_t count = 0;

    constexpr double kPad = 0.04;
    constexpr double kSlab = 0.08;

    for (int32_t i = 0; i < pointCount; ++i) {
        const Vec3d lp = impl_->worldToLocal(worldPoints[i]);
        bool inFootprint = false;
        double residual = 0.0; // positive = protruding outward, negative = recessed inward
        switch (idx) {
        case 0: // +X
            inFootprint = (lp.y >= yMin - kPad && lp.y <= yMax + kPad && lp.z >= zMin - kPad && lp.z <= zMax + kPad);
            residual = lp.x - planeCoord;
            break;
        case 1: // -X
            inFootprint = (lp.y >= yMin - kPad && lp.y <= yMax + kPad && lp.z >= zMin - kPad && lp.z <= zMax + kPad);
            residual = planeCoord - lp.x;
            break;
        case 2: // +Y
            inFootprint = (lp.x >= xMin - kPad && lp.x <= xMax + kPad && lp.z >= zMin - kPad && lp.z <= zMax + kPad);
            residual = lp.y - planeCoord;
            break;
        case 3: // -Y
            inFootprint = (lp.x >= xMin - kPad && lp.x <= xMax + kPad && lp.z >= zMin - kPad && lp.z <= zMax + kPad);
            residual = planeCoord - lp.y;
            break;
        case 4: // +Z
            inFootprint = (lp.x >= xMin - kPad && lp.x <= xMax + kPad && lp.y >= yMin - kPad && lp.y <= yMax + kPad);
            residual = lp.z - planeCoord;
            break;
        case 5: // -Z
            inFootprint = (lp.x >= xMin - kPad && lp.x <= xMax + kPad && lp.y >= yMin - kPad && lp.y <= yMax + kPad);
            residual = planeCoord - lp.z;
            break;
        }
        if (!inFootprint || std::abs(residual) > kSlab) {
            continue;
        }
        if (residual > maxProtrusion) {
            maxProtrusion = residual;
        }
        if (residual < maxRecess) {
            maxRecess = residual;
        }
        sumSq += residual * residual;
        count += 1;
    }

    out.sampleCount = count;
    out.maxProtrusionMeters = maxProtrusion;
    out.maxRecessMeters = -maxRecess; // positive depth of recess
    out.rmsMeters = (count > 0) ? std::sqrt(sumSq / static_cast<double>(count)) : 0.0;
    out.hasSignificantBump = (count >= 8) && (out.maxProtrusionMeters >= 0.008 || out.maxRecessMeters >= 0.008);
    return out;
}

PrimitiveBoxSnapshot RoomTwinEngineFacade::activePrimitiveSnapshot() const {
    return impl_->buildSnapshot();
}

} // namespace roomtwin::geometry
