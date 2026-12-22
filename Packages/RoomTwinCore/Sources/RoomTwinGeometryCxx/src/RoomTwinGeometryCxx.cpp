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
    bool userAuthoredHypothesis = false;
    double userTrimOffset = 0.0;
    bool hasFP64Baseline = false;
    double fp64BaselineInfo = 1.0 / (0.045 * 0.045);
    double fp64BaselineScale = 1.0;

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
    double appliedScaleRelStd = 0.0;
    int32_t scaleProvenanceHash = 0;
    std::set<int32_t> appliedScaleProvenances{};
    FittedShapeSnapshot activeShape{};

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
        appliedScaleRelStd = 0.0;
        scaleProvenanceHash = 0;
        appliedScaleProvenances.clear();
        activeShape = FittedShapeSnapshot{};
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
        out.widthMeters = std::max(0.01, xMax - xMin);
        out.heightMeters = std::max(0.01, yMax - yMin);
        out.depthMeters = std::max(0.01, zMax - zMin);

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

    const double hx = std::max(0.005, 0.5 * initialExtentsMeters.x);
    const double hy = std::max(0.005, 0.5 * initialExtentsMeters.y);
    const double hz = std::max(0.005, 0.5 * initialExtentsMeters.z);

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
    // Transform raw sensor face bounds into the primitive's calibrated scale frame so 4-DoF snap
    // after ruler calibration preserves calibrated dimensions instead of pulling them back to unscaled LiDAR!
    const double calS = impl_->appliedScaleFactor;
    const std::array<double, 6> observedCoords{{
        boxCenterLocal.x + (obsXMax - boxCenterLocal.x) * calS,
        boxCenterLocal.x + (obsXMin - boxCenterLocal.x) * calS,
        boxCenterLocal.y + (obsYMax - boxCenterLocal.y) * calS,
        boxCenterLocal.y + (obsYMin - boxCenterLocal.y) * calS,
        boxCenterLocal.z + (obsZMax - boxCenterLocal.z) * calS,
        boxCenterLocal.z + (obsZMin - boxCenterLocal.z) * calS,
    }};

    const bool isFirstFrame = (impl_->fusedFrameCount == 0);
    for (int i = 0; i < 6; ++i) {
        auto& f = impl_->faces[i];
        // Never overwrite an authoritative manual ruler measurement with noisier LiDAR frames.
        if (f.observability == FaceObservabilityCode::UserMeasured) {
            continue;
        }
        const double facingDot = viewDir.x * normals[i].x + viewDir.y * normals[i].y + viewDir.z * normals[i].z;
        const bool visible = facingDot > 0.22;
        const double trimmedObs = observedCoords[i] + f.userTrimOffset;

        if (isFirstFrame) {
            if (f.observability == FaceObservabilityCode::UserMeasured) {
                continue;
            }
            f.coordinate = trimmedObs;
            if (f.userAuthoredHypothesis) {
                f.information = visible ? (1.0 / (clampedNoise * clampedNoise)) : (1.0 / (0.045 * 0.045));
                f.observationCount = visible ? 1 : 0;
            } else if (visible) {
                f.observability = FaceObservabilityCode::Observed;
                f.information = 1.0 / (clampedNoise * clampedNoise);
                f.observationCount = 1;
            } else {
                // Non-visible face stays Inferred with conservative uncertainty.
                f.observability = FaceObservabilityCode::Inferred;
                f.information = 1.0 / (0.045 * 0.045);
                f.observationCount = 0;
            }
            f.hasFP64Baseline = false;
        } else if (visible) {
            if (f.observability == FaceObservabilityCode::UserMeasured) {
                continue;
            }
            const double obsInfo = (viewWeightScale * std::max(0.35, facingDot)) / (clampedNoise * clampedNoise);
            if (f.userAuthoredHypothesis) {
                // Preserve explicit user-authored face hypothesis & offset (e.g. protrusion/recess) across snap!
                const double totalInfo = f.information + obsInfo;
                f.coordinate = (f.coordinate * f.information + trimmedObs * obsInfo) / totalInfo;
                f.information = totalInfo;
            } else if (f.observability != FaceObservabilityCode::Observed) {
                // Transition from Inferred/Unknown to Observed on first direct view!
                f.observability = FaceObservabilityCode::Observed;
                f.hypothesis = FaceHypothesisCode::FlatDefault;
                f.hypothesisOffset = 0.0;
                f.coordinate = trimmedObs;
                f.information = obsInfo;
            } else {
                const double totalInfo = f.information + obsInfo;
                f.coordinate = (f.coordinate * f.information + trimmedObs * obsInfo) / totalInfo;
                f.information = totalInfo;
            }
            f.observationCount += 1;
            f.hasFP64Baseline = false;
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
    // Replace precision alongside the value so a less-precise replacement never inherits an earlier tighter floor.
    posFace.information = infoEach;
    negFace.information = infoEach;
    posFace.hasFP64Baseline = false;
    negFace.hasFP64Baseline = false;
    posFace.minStdFloor = stdEach;
    negFace.minStdFloor = stdEach;
    posFace.observability = FaceObservabilityCode::UserMeasured;
    negFace.observability = FaceObservabilityCode::UserMeasured;
    // Clear any superseded face hypothesis/offset or prior trim on this authoritative measured axis.
    posFace.hypothesis = FaceHypothesisCode::FlatDefault;
    posFace.hypothesisOffset = 0.0;
    posFace.userAuthoredHypothesis = false;
    posFace.userTrimOffset = 0.0;
    negFace.hypothesis = FaceHypothesisCode::FlatDefault;
    negFace.hypothesisOffset = 0.0;
    negFace.userAuthoredHypothesis = false;
    negFace.userTrimOffset = 0.0;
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
    f.userAuthoredHypothesis = true;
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

    // Positive delta expands outward; negative delta trims inward while preserving >= 1cm thickness.
    const double sign = (idx % 2 == 0) ? 1.0 : -1.0;
    const double before = f.coordinate;
    const double proposed = before + sign * deltaMeters;
    if (idx % 2 == 0) {
        f.coordinate = std::max(opp.coordinate + 0.01, proposed);
    } else {
        f.coordinate = std::min(opp.coordinate - 0.01, proposed);
    }
    f.userTrimOffset += (f.coordinate - before);
    return impl_->buildSnapshot();
}

PrimitiveBoxSnapshot RoomTwinEngineFacade::applyScaleCalibration(double scaleFactor, double relativeScaleStd,
                                                                 int32_t provenanceRootHash) {
    if (!impl_->primitiveInitialized) {
        return impl_->buildSnapshot();
    }
    const double targetScale = std::clamp(scaleFactor, 0.70, 1.40);
    const double relStd = std::clamp(relativeScaleStd, 0.0005, 0.05);
    const double priorScale = std::clamp(impl_->appliedScaleFactor, 0.5, 2.0);
    // Apply only the incremental ratio relative to already-applied scale so repeated taps are strictly idempotent!
    const double deltaScale = std::clamp(targetScale / priorScale, 0.5, 2.0);

    // Scale only sensor-derived axes around the current local box center; NEVER overwrite authoritative UserMeasured
    // lengths!
    if (std::abs(deltaScale - 1.0) > 1e-6) {
        for (int axis = 0; axis < 3; ++axis) {
            auto& posF = impl_->faces[axis * 2];
            auto& negF = impl_->faces[axis * 2 + 1];
            if (posF.observability == FaceObservabilityCode::UserMeasured ||
                negF.observability == FaceObservabilityCode::UserMeasured) {
                continue;
            }
            const double rawPos = posF.coordinate - posF.userTrimOffset;
            const double rawNeg = negF.coordinate - negF.userTrimOffset;
            const double rawCenter = 0.5 * (rawPos + rawNeg);
            const double rawHalf = std::max(0.005, 0.5 * (rawPos - rawNeg) * deltaScale);
            const double scaledPos = rawCenter + rawHalf + posF.userTrimOffset;
            const double scaledNeg = rawCenter - rawHalf + negF.userTrimOffset;
            if (scaledPos - scaledNeg >= 0.01) {
                posF.coordinate = scaledPos;
                negF.coordinate = scaledNeg;
            } else {
                const double mid = 0.5 * (scaledPos + scaledNeg);
                posF.coordinate = mid + 0.005;
                negF.coordinate = mid - 0.005;
            }
        }
    }

    impl_->appliedScaleFactor = targetScale;
    impl_->appliedScaleRelStd = relStd;
    impl_->scaleProvenanceHash = provenanceRootHash;

    // Provenance check: only tighten global scale information once per independent physical reference root,
    // while ALWAYS ensuring a replacement calibration with larger uncertainty raises the variance floor.
    const bool isIndependentSource =
        (provenanceRootHash == 0) || impl_->appliedScaleProvenances.insert(provenanceRootHash).second;
    for (int axis = 0; axis < 3; ++axis) {
        auto& posF = impl_->faces[axis * 2];
        auto& negF = impl_->faces[axis * 2 + 1];
        if (posF.observability == FaceObservabilityCode::UserMeasured ||
            negF.observability == FaceObservabilityCode::UserMeasured) {
            continue;
        }
        const double span = std::max(0.01, posF.coordinate - negF.coordinate);
        const double rulerAxisStd = std::max(0.001, span * relStd);
        const double scalePerFaceStd = rulerAxisStd / std::sqrt(2.0);
        const double faceScaleInfo = 1.0 / (scalePerFaceStd * scalePerFaceStd);

        for (FaceAccumulator* f : {&posF, &negF}) {
            if (f->observability != FaceObservabilityCode::Observed) {
                continue;
            }
            if (isIndependentSource) {
                f->information = std::min(faceScaleInfo, f->information * 2.2 + 0.35 * faceScaleInfo);
                f->minStdFloor =
                    std::max(scalePerFaceStd, std::min(f->minStdFloor, std::max(0.0008, rulerAxisStd * 0.5)));
            } else {
                // Same provenance root replaced with new scale/uncertainty: never tighten further,
                // but relax variance & floor if the new calibration is less precise!
                f->information = std::min(f->information, faceScaleInfo);
                f->minStdFloor = std::max(f->minStdFloor, scalePerFaceStd);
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

    // For a planar single-surface fit (vertical door, horizontal tabletop, or tilted surface), evaluate
    // flatness directly against the fitted surface plane whenever the queried face aligns with planeNormalWorld!
    if (impl_->activeShape.initialized &&
        (impl_->activeShape.detectedKind == ShapeKind::Planar || !impl_->activeShape.depthObserved)) {
        const Vec3d& c = impl_->activeShape.centerWorld;
        const Vec3d& n = impl_->activeShape.planeNormalWorld;
        const int fIdx = std::clamp(static_cast<int>(face), 0, 5);
        static constexpr std::array<Vec3d, 6> kLocalNormals{
            {{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}}};
        const double cy = std::cos(impl_->yawRadians);
        const double sy = std::sin(impl_->yawRadians);
        const Vec3d ln = kLocalNormals[static_cast<size_t>(fIdx)];
        const Vec3d worldFaceN{cy * ln.x + sy * ln.z, ln.y, -sy * ln.x + cy * ln.z};
        const double alignDot = worldFaceN.x * n.x + worldFaceN.y * n.y + worldFaceN.z * n.z;
        if (std::abs(alignDot) >= 0.45) {
            const Vec3d& u = impl_->activeShape.planeAxisUWorld;
            const Vec3d& v = impl_->activeShape.planeAxisVWorld;
            const double halfW = 0.5 * impl_->activeShape.planeWidthMeters + 0.04;
            const double halfH = 0.5 * impl_->activeShape.planeHeightMeters + 0.04;
            constexpr double kSlab = 0.08;

            double sumSq = 0.0;
            double maxProtrusion = 0.0;
            double maxRecess = 0.0;
            int32_t count = 0;
            const double sign = (alignDot >= 0.0) ? 1.0 : -1.0;

            for (int32_t i = 0; i < pointCount; ++i) {
                const Vec3d d{worldPoints[i].x - c.x, worldPoints[i].y - c.y, worldPoints[i].z - c.z};
                const double pu = d.x * u.x + d.y * u.y + d.z * u.z;
                const double pv = d.x * v.x + d.y * v.y + d.z * v.z;
                if (std::abs(pu) > halfW || std::abs(pv) > halfH) {
                    continue;
                }
                const double residual = sign * (d.x * n.x + d.y * n.y + d.z * n.z);
                if (std::abs(residual) > kSlab) {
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
            if (count > 0) {
                out.maxProtrusionMeters = maxProtrusion;
                out.maxRecessMeters = std::abs(maxRecess);
                out.rmsMeters = std::sqrt(sumSq / static_cast<double>(count));
                out.hasSignificantBump =
                    (out.maxProtrusionMeters >= 0.006 || out.maxRecessMeters >= 0.006 || out.rmsMeters >= 0.004);
            }
            return out;
        }
    }

    const int idx = std::clamp(static_cast<int>(face), 0, 5);
    const double xMax = impl_->faces[0].coordinate;
    const double xMin = impl_->faces[1].coordinate;
    const double yMax = impl_->faces[2].coordinate;
    const double yMin = impl_->faces[3].coordinate;
    const double zMax = impl_->faces[4].coordinate;
    const double zMin = impl_->faces[5].coordinate;
    const double planeCoord = impl_->faces[idx].coordinate;
    const double midX = 0.5 * (xMin + xMax);
    const double midY = 0.5 * (yMin + yMax);
    const double midZ = 0.5 * (zMin + zMax);
    const double sx = (impl_->faces[0].observability == FaceObservabilityCode::UserMeasured ||
                       impl_->faces[1].observability == FaceObservabilityCode::UserMeasured)
                          ? 1.0
                          : impl_->appliedScaleFactor;
    const double sy = (impl_->faces[2].observability == FaceObservabilityCode::UserMeasured ||
                       impl_->faces[3].observability == FaceObservabilityCode::UserMeasured)
                          ? 1.0
                          : impl_->appliedScaleFactor;
    const double sz = (impl_->faces[4].observability == FaceObservabilityCode::UserMeasured ||
                       impl_->faces[5].observability == FaceObservabilityCode::UserMeasured)
                          ? 1.0
                          : impl_->appliedScaleFactor;

    double sumSq = 0.0;
    double maxProtrusion = 0.0;
    double maxRecess = 0.0;
    int32_t count = 0;

    constexpr double kPad = 0.04;
    constexpr double kSlab = 0.08;

    for (int32_t i = 0; i < pointCount; ++i) {
        const Vec3d lpRaw = impl_->worldToLocal(worldPoints[i]);
        // Transform raw sensor samples into the primitive's calibrated scale frame so ruler calibration
        // itself is never misreported as a surface protrusion or recess!
        const Vec3d lp{midX + (lpRaw.x - midX) * sx, midY + (lpRaw.y - midY) * sy, midZ + (lpRaw.z - midZ) * sz};
        bool inFootprint = false;
        double residual = 0.0; // positive = protruding outward, negative = recessed inward
        double minAdjacentDist = 1e9;
        switch (idx) {
        case 0: // +X
            inFootprint = (lp.y >= yMin - kPad && lp.y <= yMax + kPad && lp.z >= zMin - kPad && lp.z <= zMax + kPad);
            residual = lp.x - planeCoord;
            minAdjacentDist = std::min(std::min(std::abs(lp.y - yMin), std::abs(lp.y - yMax)),
                                       std::min(std::abs(lp.z - zMin), std::abs(lp.z - zMax)));
            break;
        case 1: // -X
            inFootprint = (lp.y >= yMin - kPad && lp.y <= yMax + kPad && lp.z >= zMin - kPad && lp.z <= zMax + kPad);
            residual = planeCoord - lp.x;
            minAdjacentDist = std::min(std::min(std::abs(lp.y - yMin), std::abs(lp.y - yMax)),
                                       std::min(std::abs(lp.z - zMin), std::abs(lp.z - zMax)));
            break;
        case 2: // +Y
            inFootprint = (lp.x >= xMin - kPad && lp.x <= xMax + kPad && lp.z >= zMin - kPad && lp.z <= zMax + kPad);
            residual = lp.y - planeCoord;
            minAdjacentDist = std::min(std::min(std::abs(lp.x - xMin), std::abs(lp.x - xMax)),
                                       std::min(std::abs(lp.z - zMin), std::abs(lp.z - zMax)));
            break;
        case 3: // -Y
            inFootprint = (lp.x >= xMin - kPad && lp.x <= xMax + kPad && lp.z >= zMin - kPad && lp.z <= zMax + kPad);
            residual = planeCoord - lp.y;
            minAdjacentDist = std::min(std::min(std::abs(lp.x - xMin), std::abs(lp.x - xMax)),
                                       std::min(std::abs(lp.z - zMin), std::abs(lp.z - zMax)));
            break;
        case 4: // +Z
            inFootprint = (lp.x >= xMin - kPad && lp.x <= xMax + kPad && lp.y >= yMin - kPad && lp.y <= yMax + kPad);
            residual = lp.z - planeCoord;
            minAdjacentDist = std::min(std::min(std::abs(lp.x - xMin), std::abs(lp.x - xMax)),
                                       std::min(std::abs(lp.y - yMin), std::abs(lp.y - yMax)));
            break;
        case 5: // -Z
            inFootprint = (lp.x >= xMin - kPad && lp.x <= xMax + kPad && lp.y >= yMin - kPad && lp.y <= yMax + kPad);
            residual = planeCoord - lp.z;
            minAdjacentDist = std::min(std::min(std::abs(lp.x - xMin), std::abs(lp.x - xMax)),
                                       std::min(std::abs(lp.y - yMin), std::abs(lp.y - yMax)));
            break;
        }
        // Nearest-face membership: reject points belonging to adjacent perpendicular box walls!
        if (!inFootprint || std::abs(residual) > kSlab || std::abs(residual) > minAdjacentDist + 1e-4) {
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

namespace {

Vec3d crossVec(Vec3d a, Vec3d b) {
    return {a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x};
}

double dotVec(Vec3d a, Vec3d b) {
    return a.x * b.x + a.y * b.y + a.z * b.z;
}

// Finds the unit eigenvector corresponding to the smallest eigenvalue of a 3x3 real symmetric matrix
// using deterministic cyclic Jacobi rotations (used to extract the true best-fit plane normal).
Vec3d smallestEigenvectorSym3x3(double a00, double a01, double a02, double a11, double a12, double a22) {
    double a[3][3] = {{a00, a01, a02}, {a01, a11, a12}, {a02, a12, a22}};
    double v[3][3] = {{1, 0, 0}, {0, 1, 0}, {0, 0, 1}};

    for (int iter = 0; iter < 18; ++iter) {
        int p = 0, q = 1;
        double maxOff = std::abs(a[0][1]);
        if (std::abs(a[0][2]) > maxOff) {
            maxOff = std::abs(a[0][2]);
            p = 0;
            q = 2;
        }
        if (std::abs(a[1][2]) > maxOff) {
            maxOff = std::abs(a[1][2]);
            p = 1;
            q = 2;
        }
        if (maxOff < 1e-13) {
            break;
        }
        const double diff = a[q][q] - a[p][p];
        double t = 0.0;
        if (std::abs(a[p][q]) < std::abs(diff) * 1e-18) {
            t = a[p][q] / diff;
        } else {
            const double phi = diff / (2.0 * a[p][q]);
            t = 1.0 / (std::abs(phi) + std::sqrt(phi * phi + 1.0));
            if (phi < 0.0) {
                t = -t;
            }
        }
        const double c = 1.0 / std::sqrt(1.0 + t * t);
        const double s = t * c;
        const double tau = s / (1.0 + c);
        const double apq = a[p][q];
        a[p][q] = 0.0;
        a[q][p] = 0.0;
        a[p][p] -= t * apq;
        a[q][q] += t * apq;
        for (int r = 0; r < 3; ++r) {
            if (r != p && r != q) {
                const double arp = a[r][p];
                const double arq = a[r][q];
                a[r][p] = arp - s * (arq + tau * arp);
                a[p][r] = a[r][p];
                a[r][q] = arq + s * (arp - tau * arq);
                a[q][r] = a[r][q];
            }
        }
        for (int r = 0; r < 3; ++r) {
            const double vrp = v[r][p];
            const double vrq = v[r][q];
            v[r][p] = vrp - s * (vrq + tau * vrp);
            v[r][q] = vrq + s * (vrp - tau * vrq);
        }
    }

    int minIdx = 0;
    if (a[1][1] < a[minIdx][minIdx]) {
        minIdx = 1;
    }
    if (a[2][2] < a[minIdx][minIdx]) {
        minIdx = 2;
    }
    return normalizeVec({v[0][minIdx], v[1][minIdx], v[2][minIdx]});
}

// Robust 2-pass PCA plane normal estimator: pass 1 fits all points, pass 2 refits on inliers within +/-3.5cm
// so protruding door handles or recessed door frames never tilt the fitted door plane!
Vec3d estimateRobustPlaneNormal(const Vec3d* pts, int32_t count, Vec3d centroid, Vec3d fallbackNormal) {
    if (!pts || count < 6) {
        return normalizeVec(fallbackNormal);
    }
    auto fitCovNormal = [&](const std::vector<int32_t>& indices) -> Vec3d {
        if (indices.size() < 6) {
            return normalizeVec(fallbackNormal);
        }
        double mx = 0, my = 0, mz = 0;
        for (int32_t idx : indices) {
            mx += pts[idx].x;
            my += pts[idx].y;
            mz += pts[idx].z;
        }
        const double inv = 1.0 / static_cast<double>(indices.size());
        mx *= inv;
        my *= inv;
        mz *= inv;
        double c00 = 0, c01 = 0, c02 = 0, c11 = 0, c12 = 0, c22 = 0;
        for (int32_t idx : indices) {
            const double dx = pts[idx].x - mx;
            const double dy = pts[idx].y - my;
            const double dz = pts[idx].z - mz;
            c00 += dx * dx;
            c01 += dx * dy;
            c02 += dx * dz;
            c11 += dy * dy;
            c12 += dy * dz;
            c22 += dz * dz;
        }
        return smallestEigenvectorSym3x3(c00, c01, c02, c11, c12, c22);
    };

    std::vector<int32_t> allIdx(static_cast<size_t>(count));
    for (int32_t i = 0; i < count; ++i) {
        allIdx[static_cast<size_t>(i)] = i;
    }
    Vec3d n1 = fitCovNormal(allIdx);

    std::vector<double> signedD;
    signedD.reserve(static_cast<size_t>(count));
    for (int32_t i = 0; i < count; ++i) {
        const Vec3d d{pts[i].x - centroid.x, pts[i].y - centroid.y, pts[i].z - centroid.z};
        signedD.push_back(dotVec(d, n1));
    }
    std::vector<double> sortedD = signedD;
    std::sort(sortedD.begin(), sortedD.end());
    const double med = quantileSorted(sortedD, 0.5);

    std::vector<int32_t> inliers;
    inliers.reserve(static_cast<size_t>(count));
    for (int32_t i = 0; i < count; ++i) {
        if (std::abs(signedD[static_cast<size_t>(i)] - med) <= 0.035) {
            inliers.push_back(i);
        }
    }
    if (inliers.size() >= static_cast<size_t>(count / 2) && inliers.size() >= 6) {
        return fitCovNormal(inliers);
    }
    return n1;
}

// Algebraic Kasa circle fit in 2D (x, z) via closed-form 3x3 normal equations.
// Returns false if points are collinear or degenerate.
bool fitCircle2DKasa(const std::vector<double>& xs, const std::vector<double>& zs, double& outCx, double& outCz,
                     double& outRadius, double& outRms) {
    const size_t n = xs.size();
    if (n < 6) {
        return false;
    }
    double mx = 0.0, mz = 0.0;
    for (size_t i = 0; i < n; ++i) {
        mx += xs[i];
        mz += zs[i];
    }
    mx /= static_cast<double>(n);
    mz /= static_cast<double>(n);

    // Centered coordinates (u, v) for numerical conditioning:
    // u^2 + v^2 = 2*uc*u + 2*vc*v + c0
    double suu = 0.0, suv = 0.0, svv = 0.0, suuu = 0.0, svvv = 0.0, suvv = 0.0, svuu = 0.0;
    for (size_t i = 0; i < n; ++i) {
        const double u = xs[i] - mx;
        const double v = zs[i] - mz;
        const double uu = u * u;
        const double vv = v * v;
        suu += uu;
        suv += u * v;
        svv += vv;
        suuu += uu * u;
        svvv += vv * v;
        suvv += u * vv;
        svuu += v * uu;
    }
    const double det = suu * svv - suv * suv;
    if (std::abs(det) < 1e-10) {
        return false;
    }
    const double rhs1 = 0.5 * (suuu + suvv);
    const double rhs2 = 0.5 * (svvv + svuu);
    const double uc = (rhs1 * svv - rhs2 * suv) / det;
    const double vc = (suu * rhs2 - suv * rhs1) / det;

    double sumR = 0.0;
    for (size_t i = 0; i < n; ++i) {
        const double u = xs[i] - mx;
        const double v = zs[i] - mz;
        sumR += std::hypot(u - uc, v - vc);
    }
    const double radius = sumR / static_cast<double>(n);
    if (!std::isfinite(radius) || radius < 0.015 || radius > 3.5) {
        return false;
    }

    double sumSqErr = 0.0;
    for (size_t i = 0; i < n; ++i) {
        const double u = xs[i] - mx;
        const double v = zs[i] - mz;
        const double e = std::hypot(u - uc, v - vc) - radius;
        sumSqErr += e * e;
    }

    outCx = mx + uc;
    outCz = mz + vc;
    outRadius = radius;
    outRms = std::sqrt(sumSqErr / static_cast<double>(n));
    return true;
}

} // namespace

FittedShapeSnapshot RoomTwinEngineFacade::fitMultiShape(const Vec3d* worldPoints, int32_t pointCount,
                                                        Vec3d seedWorldPos, Vec3d seedNormalWorld,
                                                        ShapeKind requestedKind, Vec3d cameraWorldPos,
                                                        double depthNoiseMeters) {
    if (!worldPoints || pointCount < 8) {
        return impl_->activeShape;
    }

    const double noise = std::clamp(depthNoiseMeters, 0.003, 0.06);
    const double invN = 1.0 / static_cast<double>(pointCount);

    double sx = 0.0, sy = 0.0, sz = 0.0;
    for (int32_t i = 0; i < pointCount; ++i) {
        sx += worldPoints[i].x;
        sy += worldPoints[i].y;
        sz += worldPoints[i].z;
    }
    const Vec3d centroid{sx * invN, sy * invN, sz * invN};

    // --- 1. Robust Planar Fit (2-pass PCA so tilted reticle rays, door handles & frame steps never corrupt the plane)
    // ---
    Vec3d planeN = estimateRobustPlaneNormal(worldPoints, pointCount, centroid, seedNormalWorld);
    const bool hasPriorPlanar = impl_->activeShape.initialized && impl_->activeShape.detectedKind == ShapeKind::Planar;
    if (hasPriorPlanar) {
        // Stabilize the established physical plane normal across refits so orbiting behind a vertical plane
        // NEVER flips +/-X / +/-Z face identities or moves retained trims to the opposite edge!
        if (dotVec(planeN, impl_->activeShape.planeNormalWorld) < 0.0) {
            planeN = {-planeN.x, -planeN.y, -planeN.z};
        }
    } else {
        // Initial fit: orient plane normal toward the camera.
        const Vec3d toCam =
            normalizeVec({cameraWorldPos.x - centroid.x, cameraWorldPos.y - centroid.y, cameraWorldPos.z - centroid.z});
        if (dotVec(planeN, toCam) < 0.0) {
            planeN = {-planeN.x, -planeN.y, -planeN.z};
        }
    }

    Vec3d planeU{}, planeV{};
    if (std::abs(planeN.y) < 0.70) {
        // Vertical / tilted surface (e.g. door, wall): lock V to world up so width/height match real door W x H!
        planeN = normalizeVec({planeN.x, planeN.y, planeN.z});
        planeU = normalizeVec(crossVec({0.0, 1.0, 0.0}, planeN));
        planeV = normalizeVec(crossVec(planeN, planeU));
    } else {
        // Horizontal surface (e.g. tabletop, floor): align U with principal XZ direction via 2D PCA.
        double cxx = 0.0, czz = 0.0, cxz = 0.0;
        for (int32_t i = 0; i < pointCount; ++i) {
            const double dx = worldPoints[i].x - centroid.x;
            const double dz = worldPoints[i].z - centroid.z;
            cxx += dx * dx;
            czz += dz * dz;
            cxz += dx * dz;
        }
        const double aniso = std::hypot(cxx - czz, 2.0 * cxz);
        const double trace = cxx + czz + 1e-9;
        if (hasPriorPlanar && aniso <= 0.08 * trace) {
            // Nearly square horizontal surface: preserve established in-plane U axis so minor sampling shifts
            // NEVER jump 90° and reassign retained face trims to a different edge!
            const Vec3d priorU = impl_->activeShape.planeAxisUWorld;
            const double projN = dotVec(priorU, planeN);
            planeU =
                normalizeVec({priorU.x - projN * planeN.x, priorU.y - projN * planeN.y, priorU.z - projN * planeN.z});
        } else {
            const double majorAng = 0.5 * std::atan2(2.0 * cxz, cxx - czz);
            if (hasPriorPlanar) {
                const Vec3d priorU = impl_->activeShape.planeAxisUWorld;
                double bestDot = -2.0;
                for (int k = 0; k < 4; ++k) {
                    const double ang = majorAng + k * (0.5 * M_PI);
                    const Vec3d cand = normalizeVec({std::cos(ang), 0.0, std::sin(ang)});
                    const double d = dotVec(cand, priorU);
                    if (d > bestDot) {
                        bestDot = d;
                        planeU = cand;
                    }
                }
            } else {
                planeU = normalizeVec({std::cos(majorAng), 0.0, std::sin(majorAng)});
            }
        }
        planeV = normalizeVec(crossVec(planeN, planeU));
        planeU = normalizeVec(crossVec(planeV, planeN));
    }

    std::vector<double> us, vs, ns;
    us.reserve(static_cast<size_t>(pointCount));
    vs.reserve(static_cast<size_t>(pointCount));
    ns.reserve(static_cast<size_t>(pointCount));
    for (int32_t i = 0; i < pointCount; ++i) {
        const Vec3d d{worldPoints[i].x - centroid.x, worldPoints[i].y - centroid.y, worldPoints[i].z - centroid.z};
        us.push_back(dotVec(d, planeU));
        vs.push_back(dotVec(d, planeV));
        ns.push_back(dotVec(d, planeN));
    }
    std::sort(us.begin(), us.end());
    std::sort(vs.begin(), vs.end());
    std::sort(ns.begin(), ns.end());

    const double uMin = quantileSorted(us, 0.02);
    const double uMax = quantileSorted(us, 0.98);
    const double vMin = quantileSorted(vs, 0.02);
    const double vMax = quantileSorted(vs, 0.98);
    const double nMed = quantileSorted(ns, 0.50);
    const double coreThick = std::max(0.0, quantileSorted(ns, 0.85) - quantileSorted(ns, 0.15));
    const double fullThick = std::max(0.0, quantileSorted(ns, 0.95) - quantileSorted(ns, 0.05));

    // Evaluate plane inliers within +/- 3.5cm of the median plane to stay immune to door handles/trim.
    double inlierErrSq = 0.0;
    int32_t inlierCount = 0;
    for (double nn : ns) {
        const double e = nn - nMed;
        if (std::abs(e) <= 0.035) {
            inlierErrSq += e * e;
            inlierCount += 1;
        }
    }
    const double inlierRatio = static_cast<double>(inlierCount) * invN;
    const double planeRms = (inlierCount > 0) ? std::sqrt(inlierErrSq / static_cast<double>(inlierCount)) : fullThick;
    const double planeW = std::max(0.03, uMax - uMin);
    const double planeH = std::max(0.03, vMax - vMin);
    const double planeThick = fullThick;
    const double uMid = 0.5 * (uMin + uMax);
    const double vMid = 0.5 * (vMin + vMax);
    const Vec3d planeCenterWorld{
        centroid.x + planeU.x * uMid + planeV.x * vMid + planeN.x * nMed,
        centroid.y + planeU.y * uMid + planeV.y * vMid + planeN.y * nMed,
        centroid.z + planeU.z * uMid + planeV.z * vMid + planeN.z * nMed,
    };

    // --- 2. Oriented 4-DoF Box Fit (Manhattan 90° Wall-Aligned Optimization) ---
    // Note: 2D XZ PCA tilts diagonally (~30-45°) on L-shaped partial scans (e.g. front + 1 side of a shoe cabinet).
    // Optimizing robust L1 perimeter residual over theta in [0, pi/2) locks onto the true orthogonal walls (< 0.5°).
    std::vector<double> wx, wy, wz;
    wx.reserve(static_cast<size_t>(pointCount));
    wy.reserve(static_cast<size_t>(pointCount));
    wz.reserve(static_cast<size_t>(pointCount));
    for (int32_t i = 0; i < pointCount; ++i) {
        wx.push_back(worldPoints[i].x);
        wy.push_back(worldPoints[i].y);
        wz.push_back(worldPoints[i].z);
    }

    std::vector<double> sortedAllY = wy;
    std::sort(sortedAllY.begin(), sortedAllY.end());
    const double yBandLow = quantileSorted(sortedAllY, 0.08);
    const double yBandHigh = quantileSorted(sortedAllY, 0.85);

    std::vector<std::pair<double, double>> sideXZ;
    sideXZ.reserve(256);
    const int32_t stride = std::max<int32_t>(1, pointCount / 240);
    for (int32_t i = 0; i < pointCount; i += stride) {
        if (wy[i] >= yBandLow && wy[i] <= yBandHigh) {
            sideXZ.emplace_back(wx[i] - centroid.x, wz[i] - centroid.z);
        }
    }
    if (sideXZ.size() < 12) {
        sideXZ.clear();
        for (int32_t i = 0; i < pointCount; i += stride) {
            sideXZ.emplace_back(wx[i] - centroid.x, wz[i] - centroid.z);
        }
    }

    auto scoreManhattanYaw = [&](double theta) -> double {
        const double ct = std::cos(-theta);
        const double st = std::sin(-theta);
        std::vector<double> us, vs;
        us.reserve(sideXZ.size());
        vs.reserve(sideXZ.size());
        for (const auto& p : sideXZ) {
            us.push_back(ct * p.first + st * p.second);
            vs.push_back(-st * p.first + ct * p.second);
        }
        std::vector<double> sU = us, sV = vs;
        std::sort(sU.begin(), sU.end());
        std::sort(sV.begin(), sV.end());
        const double uMin = quantileSorted(sU, 0.03);
        const double uMax = quantileSorted(sU, 0.97);
        const double vMin = quantileSorted(sV, 0.03);
        const double vMax = quantileSorted(sV, 0.97);

        double loss = 0.0;
        for (size_t i = 0; i < us.size(); ++i) {
            const double dU = std::min(std::abs(us[i] - uMin), std::abs(us[i] - uMax));
            const double dV = std::min(std::abs(vs[i] - vMin), std::abs(vs[i] - vMax));
            const double dEdge = std::min(dU, dV);
            loss += std::min(dEdge, 0.06);
        }
        const double meanEdge = loss / std::max<double>(1.0, static_cast<double>(us.size()));
        const double areaPenalty = 0.015 * std::max(0.01, (uMax - uMin) * (vMax - vMin));
        return meanEdge + areaPenalty;
    };

    const double camDx = cameraWorldPos.x - centroid.x;
    const double camDz = cameraWorldPos.z - centroid.z;
    double bestBaseYaw = 0.0;
    double bestScore = 1e18;
    for (int deg = 0; deg < 90; ++deg) {
        const double th = static_cast<double>(deg) * (M_PI / 180.0);
        const double sc = scoreManhattanYaw(th);
        if (sc < bestScore) {
            bestScore = sc;
            bestBaseYaw = th;
        }
    }
    // Fine refinement (±1.5° in 0.15° increments)
    for (int step = -10; step <= 10; ++step) {
        const double th = bestBaseYaw + static_cast<double>(step) * (0.15 * M_PI / 180.0);
        const double sc = scoreManhattanYaw(th);
        if (sc < bestScore) {
            bestScore = sc;
            bestBaseYaw = th;
        }
    }

    double boxYaw = bestBaseYaw;
    if (impl_->primitiveInitialized) {
        // Preserve the established physical X/Z axes across keyframes when the camera orbits around the object!
        const double priorYaw = impl_->yawRadians;
        double bestCos = -2.0;
        for (int k = 0; k < 4; ++k) {
            const double cand = bestBaseYaw + k * (0.5 * M_PI);
            const double align = std::cos(cand - priorYaw);
            if (align > bestCos) {
                bestCos = align;
                boxYaw = cand;
            }
        }
    } else {
        double bestDot = -2.0;
        for (int k = 0; k < 4; ++k) {
            const double cand = bestBaseYaw + k * (0.5 * M_PI);
            const double d = std::sin(cand) * camDx + std::cos(cand) * camDz;
            if (d > bestDot) {
                bestDot = d;
                boxYaw = cand;
            }
        }
    }

    const double cy = std::cos(-boxYaw);
    const double syaw = std::sin(-boxYaw);
    std::vector<double> lxs, lys, lzs;
    lxs.reserve(static_cast<size_t>(pointCount));
    lys.reserve(static_cast<size_t>(pointCount));
    lzs.reserve(static_cast<size_t>(pointCount));
    for (int32_t i = 0; i < pointCount; ++i) {
        const double dx = worldPoints[i].x - centroid.x;
        const double dy = worldPoints[i].y - centroid.y;
        const double dz = worldPoints[i].z - centroid.z;
        lxs.push_back(cy * dx + syaw * dz);
        lys.push_back(dy);
        lzs.push_back(-syaw * dx + cy * dz);
    }
    std::vector<double> sLx = lxs, sLy = lys, sLz = lzs;
    std::sort(sLx.begin(), sLx.end());
    std::sort(sLy.begin(), sLy.end());
    std::sort(sLz.begin(), sLz.end());

    // Snap each box face to the dominant wall-density peak near that boundary (filters out sparse plush toys
    // sticking above a cabinet top and stray brush wall/shoe bleed on the sides so faces sit flush on real wood!).
    auto snapBoundaryFace = [](const std::vector<double>& sortedVals, bool isUpper) -> double {
        if (sortedVals.size() < 16) {
            return quantileSorted(sortedVals, isUpper ? 0.95 : 0.05);
        }
        const double qOuter = quantileSorted(sortedVals, isUpper ? 0.97 : 0.03);
        const double qInner = quantileSorted(sortedVals, isUpper ? 0.80 : 0.20);
        const double span = std::abs(qOuter - qInner);
        if (span < 0.035) {
            return quantileSorted(sortedVals, isUpper ? 0.95 : 0.05);
        }
        // Build a 1.5cm bin histogram across the outer 18cm band to locate the real solid wall/tabletop plane!
        const double bandDepth = std::min(0.18, span);
        const double binW = 0.015;
        const int numBins = std::max(3, static_cast<int>(std::ceil(bandDepth / binW)));
        std::vector<int> counts(static_cast<size_t>(numBins), 0);
        std::vector<double> sums(static_cast<size_t>(numBins), 0.0);
        for (double v : sortedVals) {
            const double d = isUpper ? (qOuter - v) : (v - qOuter);
            if (d >= 0.0 && d < bandDepth) {
                const int b = std::min(numBins - 1, static_cast<int>(d / binW));
                counts[static_cast<size_t>(b)] += 1;
                sums[static_cast<size_t>(b)] += v;
            }
        }
        // Find outermost strong peak (>= 60% of max bin count in this band)
        int maxCount = 0;
        for (int c : counts)
            maxCount = std::max(maxCount, c);
        if (maxCount < 4) {
            return quantileSorted(sortedVals, isUpper ? 0.95 : 0.05);
        }
        const int threshold = std::max(3, static_cast<int>(std::round(maxCount * 0.55)));
        for (int b = 0; b < numBins; ++b) {
            if (counts[static_cast<size_t>(b)] >= threshold) {
                return sums[static_cast<size_t>(b)] / static_cast<double>(counts[static_cast<size_t>(b)]);
            }
        }
        return quantileSorted(sortedVals, isUpper ? 0.95 : 0.05);
    };

    const double lxMin = snapBoundaryFace(sLx, false);
    const double lxMax = snapBoundaryFace(sLx, true);
    const double lyMin = quantileSorted(sLy, 0.03);
    const double lyMax = snapBoundaryFace(sLy, true);
    const double lzMin = snapBoundaryFace(sLz, false);
    const double lzMax = snapBoundaryFace(sLz, true);
    const double boxW = std::max(0.02, lxMax - lxMin);
    const double boxH = std::max(0.02, lyMax - lyMin);
    const double boxD = std::max(0.02, lzMax - lzMin);

    // Measure rectangular perimeter RMS in XZ (for side-wall points) to compare Box vs Cylinder objectively.
    double boxPerimSq = 0.0;
    int32_t sideCount = 0;
    for (size_t i = 0; i < lxs.size(); ++i) {
        // Skip top/bottom cap interior points so caps don't bias side-wall perimeter RMS.
        if (lys[i] > lyMax - 0.02 || lys[i] < lyMin + 0.02) {
            continue;
        }
        const double distX = std::min(std::abs(lxs[i] - lxMin), std::abs(lxs[i] - lxMax));
        const double distZ = std::min(std::abs(lzs[i] - lzMin), std::abs(lzs[i] - lzMax));
        const double dEdge = std::min(distX, distZ);
        boxPerimSq += dEdge * dEdge;
        sideCount += 1;
    }
    const double boxPerimRms = (sideCount >= 8) ? std::sqrt(boxPerimSq / static_cast<double>(sideCount)) : 0.03;

    const double lcx = 0.5 * (lxMin + lxMax);
    const double lcy = 0.5 * (lyMin + lyMax);
    const double lcz = 0.5 * (lzMin + lzMax);
    const double cPos = std::cos(boxYaw);
    const double sPos = std::sin(boxYaw);
    const Vec3d boxCenterWorld{
        centroid.x + cPos * lcx + sPos * lcz,
        centroid.y + lcy,
        centroid.z - sPos * lcx + cPos * lcz,
    };

    // --- 3. Vertical Cylinder / Round-Edge Fit (Algebraic Circle in XZ on side wall points) ---
    std::vector<double> cylXs, cylZs;
    cylXs.reserve(static_cast<size_t>(pointCount));
    cylZs.reserve(static_cast<size_t>(pointCount));
    for (int32_t i = 0; i < pointCount; ++i) {
        if (lys[i] <= lyMax - 0.015 && lys[i] >= lyMin + 0.015) {
            cylXs.push_back(wx[i]);
            cylZs.push_back(wz[i]);
        }
    }
    if (cylXs.size() < 8) {
        cylXs = wx;
        cylZs = wz;
    }
    double cylCx = boxCenterWorld.x;
    double cylCz = boxCenterWorld.z;
    double cylRadius = 0.25 * (boxW + boxD);
    double cylRms = 0.05;
    const bool cylFitOk = fitCircle2DKasa(cylXs, cylZs, cylCx, cylCz, cylRadius, cylRms);

    // Check angular coverage around the fitted circle so a flat wall arc isn't misclassified as a giant cylinder.
    double angularSpanRad = 0.0;
    if (cylFitOk && cylXs.size() >= 8) {
        std::vector<double> angs;
        angs.reserve(cylXs.size());
        for (size_t i = 0; i < cylXs.size(); ++i) {
            angs.push_back(std::atan2(cylZs[i] - cylCz, cylXs[i] - cylCx));
        }
        std::sort(angs.begin(), angs.end());
        double maxGap = (angs.front() + 2.0 * M_PI) - angs.back();
        for (size_t i = 1; i < angs.size(); ++i) {
            maxGap = std::max(maxGap, angs[i] - angs[i - 1]);
        }
        angularSpanRad = std::max(0.0, 2.0 * M_PI - maxGap);
    }

    // --- 4. Model Selection (Auto vs User-Requested) ---
    const double majorPlanar = std::max(planeW, planeH);
    // Single-surface planar check: >=75% of painted points lie on a single thin slab (immune to door handles/recessed
    // trim).
    const bool isSinglePlanarSurface =
        (inlierRatio >= 0.75 && coreThick < 0.055 && planeRms < 0.022 && majorPlanar > 2.5 * std::max(0.02, coreThick));

    ShapeKind chosen = requestedKind;
    if (requestedKind == ShapeKind::Auto) {
        const double aspectXZ = std::min(boxW, boxD) / std::max(0.02, std::max(boxW, boxD));
        const bool isCylinder = cylFitOk && (angularSpanRad >= 1.15) && (cylRadius <= 1.2) && (cylRms < 0.020) &&
                                (cylRms < 0.85 * boxPerimRms) && (aspectXZ > 0.65);

        if (isSinglePlanarSurface) {
            chosen = ShapeKind::Planar;
        } else if (isCylinder) {
            chosen = ShapeKind::Cylinder;
        } else if (boxPerimRms < 0.065) {
            chosen = ShapeKind::Box;
        } else {
            chosen = ShapeKind::Freeform;
        }
    }

    // Snapshot authoritative user refinements (manual ruler dimensions, scale calibration, face hypotheses)
    // BEFORE re-fitting from updated mesh points so auto/manual keyframes NEVER wipe user refinements!
    const bool hadPriorPrimitive = impl_->primitiveInitialized;
    const std::array<FaceAccumulator, 6> priorFaces = impl_->faces;
    const double priorScaleFactor = impl_->appliedScaleFactor;
    const double priorScaleRelStd = impl_->appliedScaleRelStd;
    const std::set<int32_t> priorScaleProvenances = impl_->appliedScaleProvenances;
    const int32_t priorScaleHash = impl_->scaleProvenanceHash;
    const int32_t priorFusedFrames = impl_->fusedFrameCount;
    const std::set<int32_t> priorViewBins = impl_->visitedViewBins;

    // Keep internal box primitive synchronized so Edit / Face Hypothesis / Ruler / 4-State Fit always stay live!
    const double effStd = std::max(0.0025, noise / std::sqrt(std::max(1.0, static_cast<double>(pointCount) / 24.0)));
    const bool isHorizontalPlanar = (chosen == ShapeKind::Planar && std::abs(planeN.y) >= 0.5);
    if (chosen == ShapeKind::Cylinder) {
        const double diam = 2.0 * cylRadius;
        initializeActivePrimitive({cylCx, boxCenterWorld.y, cylCz}, boxYaw, {diam, boxH, diam});
    } else if (chosen == ShapeKind::Planar) {
        if (isHorizontalPlanar) {
            // Horizontal / steeply tilted plane (e.g. tabletop, shelf, floor): align yaw to planeU in XZ
            // and project the actual planar rectangle into world-aligned bounding extents rather than
            // collapsing it into a vertical wall primitive!
            const double uHorizLen = std::hypot(planeU.x, planeU.z);
            const double pYaw = (uHorizLen > 1e-6) ? std::atan2(-planeU.z, planeU.x) : std::atan2(-planeV.z, planeV.x);
            const double cy = std::cos(pYaw);
            const double sy = std::sin(pYaw);
            double minLX = 1e9, maxLX = -1e9, minLY = 1e9, maxLY = -1e9, minLZ = 1e9, maxLZ = -1e9;
            for (double su : {-0.5 * planeW, 0.5 * planeW}) {
                for (double sv : {-0.5 * planeH, 0.5 * planeH}) {
                    const Vec3d d{planeU.x * su + planeV.x * sv, planeU.y * su + planeV.y * sv,
                                  planeU.z * su + planeV.z * sv};
                    const double lx = cy * d.x - sy * d.z;
                    const double ly = d.y;
                    const double lz = sy * d.x + cy * d.z;
                    minLX = std::min(minLX, lx);
                    maxLX = std::max(maxLX, lx);
                    minLY = std::min(minLY, ly);
                    maxLY = std::max(maxLY, ly);
                    minLZ = std::min(minLZ, lz);
                    maxLZ = std::max(maxLZ, lz);
                }
            }
            const double extX = std::max(0.02, maxLX - minLX);
            const double extY = std::max(0.02, maxLY - minLY);
            const double extZ = std::max(0.02, maxLZ - minLZ);
            initializeActivePrimitive(planeCenterWorld, pYaw, {extX, extY, extZ});
        } else {
            const double pYaw = std::atan2(planeN.x, planeN.z);
            // Vertical planar surface (e.g. closed door): do not fabricate a thickness/depth — back face is Unknown
            // until observed or entered!
            initializeActivePrimitive(planeCenterWorld, pYaw, {planeW, planeH, 0.02});
        }
    } else {
        initializeActivePrimitive(boxCenterWorld, boxYaw, {boxW, boxH, boxD});
    }
    // Measure genuine 2D surface evidence on each of the 6 primitive faces so camera motion alone
    // can NEVER fabricate Observed confidence on unscanned faces (e.g. edge points of an adjacent face).
    const double cY = std::cos(impl_->yawRadians);
    const double sY = std::sin(impl_->yawRadians);
    const double spans[3] = {
        std::max(0.01, impl_->faces[0].coordinate - impl_->faces[1].coordinate),
        std::max(0.01, impl_->faces[2].coordinate - impl_->faces[3].coordinate),
        std::max(0.01, impl_->faces[4].coordinate - impl_->faces[5].coordinate),
    };
    int32_t faceSupportCount[6] = {};
    double faceMinOrth1[6], faceMaxOrth1[6], faceMinOrth2[6], faceMaxOrth2[6];
    for (int i = 0; i < 6; ++i) {
        faceMinOrth1[i] = faceMinOrth2[i] = 1e9;
        faceMaxOrth1[i] = faceMaxOrth2[i] = -1e9;
    }
    for (int32_t k = 0; k < pointCount; ++k) {
        const double dx = worldPoints[k].x - impl_->anchorOriginWorld.x;
        const double dy = worldPoints[k].y - impl_->anchorOriginWorld.y;
        const double dz = worldPoints[k].z - impl_->anchorOriginWorld.z;
        const double loc[3] = {cY * dx - sY * dz, dy, sY * dx + cY * dz};
        for (int a = 0; a < 3; ++a) {
            const int b1 = (a + 1) % 3;
            const int b2 = (a + 2) % 3;
            const double slabTol = std::min(0.025, std::max(0.008, 0.15 * spans[a]));
            for (int side = 0; side < 2; ++side) {
                const int fIdx = a * 2 + side;
                if (std::abs(loc[a] - impl_->faces[fIdx].coordinate) <= slabTol) {
                    faceSupportCount[fIdx] += 1;
                    faceMinOrth1[fIdx] = std::min(faceMinOrth1[fIdx], loc[b1]);
                    faceMaxOrth1[fIdx] = std::max(faceMaxOrth1[fIdx], loc[b1]);
                    faceMinOrth2[fIdx] = std::min(faceMinOrth2[fIdx], loc[b2]);
                    faceMaxOrth2[fIdx] = std::max(faceMaxOrth2[fIdx], loc[b2]);
                }
            }
        }
    }
    bool faceHasSurfaceEvidence[6] = {};
    for (int a = 0; a < 3; ++a) {
        const int b1 = (a + 1) % 3;
        const int b2 = (a + 2) % 3;
        for (int side = 0; side < 2; ++side) {
            const int fIdx = a * 2 + side;
            if (faceSupportCount[fIdx] < 4) {
                continue;
            }
            const double span1 = faceMaxOrth1[fIdx] - faceMinOrth1[fIdx];
            const double span2 = faceMaxOrth2[fIdx] - faceMinOrth2[fIdx];
            const bool ok1 = (spans[b1] < 0.04) || (span1 >= std::max(0.02, 0.15 * spans[b1]));
            const bool ok2 = (spans[b2] < 0.04) || (span2 >= std::max(0.02, 0.15 * spans[b2]));
            faceHasSurfaceEvidence[fIdx] = ok1 && ok2;
        }
    }

    // Propagate realistic observation counts & observability ONLY where both visibility AND surface evidence exist!
    const Vec3d viewFromBox =
        normalizeVec({cameraWorldPos.x - impl_->anchorOriginWorld.x, cameraWorldPos.y - impl_->anchorOriginWorld.y,
                      cameraWorldPos.z - impl_->anchorOriginWorld.z});
    const std::array<Vec3d, 6> localNormals{{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}}};
    for (int i = 0; i < 6; ++i) {
        const Vec3d wn{cY * localNormals[i].x + sY * localNormals[i].z, localNormals[i].y,
                       -sY * localNormals[i].x + cY * localNormals[i].z};
        const bool vis = dotVec(wn, viewFromBox) > 0.15;
        if (vis && faceHasSurfaceEvidence[i]) {
            impl_->faces[i].observability = FaceObservabilityCode::Observed;
            impl_->faces[i].information = 1.0 / (effStd * effStd);
            impl_->faces[i].observationCount = std::max(1, faceSupportCount[i]);
        } else if (hadPriorPrimitive && priorFaces[i].observability == FaceObservabilityCode::Observed) {
            // Retain previously observed face evidence as the camera orbits around to the opposite side!
            impl_->faces[i].observability = FaceObservabilityCode::Observed;
            impl_->faces[i].information = std::max(1.0 / (effStd * effStd), priorFaces[i].information);
            impl_->faces[i].observationCount = std::max(1, priorFaces[i].observationCount);
            impl_->faces[i].minStdFloor = std::min(impl_->faces[i].minStdFloor, priorFaces[i].minStdFloor);
        } else {
            impl_->faces[i].observability = FaceObservabilityCode::Inferred;
            impl_->faces[i].information = 1.0 / (0.035 * 0.035);
            impl_->faces[i].observationCount = 0;
        }
    }
    // Check for genuine opposing-surface evidence along the FITTED PLANE NORMAL `ns` (not hardcoded Z!)
    // so horizontal tabletops requested as Box/Freeform are never misclassified as having observed thickness!
    const double rawNormalSpan = ns.empty() ? 0.0 : (ns.back() - ns.front());
    int32_t nearPosNCount = 0;
    int32_t nearNegNCount = 0;
    if (rawNormalSpan >= 0.020) {
        const double band = std::min(0.012, 0.30 * rawNormalSpan);
        const double nMax = ns.back();
        const double nMin = ns.front();
        for (double nVal : ns) {
            const bool nearPos = std::abs(nVal - nMax) <= band;
            const bool nearNeg = std::abs(nVal - nMin) <= band;
            if (nearPos && !nearNeg)
                nearPosNCount += 1;
            else if (nearNeg && !nearPos)
                nearNegNCount += 1;
        }
    }
    const bool hasOpposingSurfaceFaces = (rawNormalSpan >= 0.020 && nearPosNCount >= 6 && nearNegNCount >= 6);
    const bool isUnobservedSingleSurface =
        (chosen == ShapeKind::Planar) || (isSinglePlanarSurface && !hasOpposingSurfaceFaces);

    if (isUnobservedSingleSurface) {
        // Closed door / tabletop single-face scan: opposite face thickness has zero physical observation!
        const bool isHorizSurface = std::abs(planeN.y) >= 0.5;
        const int hiddenFaceIdx = isHorizSurface ? (planeN.y >= 0.0 ? 3 : 2) : 5;
        impl_->faces[hiddenFaceIdx].observability = FaceObservabilityCode::Unknown;
        impl_->faces[hiddenFaceIdx].hypothesis = FaceHypothesisCode::UnboundedUnknown;
    }

    // Restore authoritative scale calibration, manual dimensions, and user face hypotheses across refits!
    double finalPlaneW = planeW;
    double finalPlaneH = planeH;
    double finalCylRadius = cylRadius;
    double finalCylHeight = boxH;
    if (hadPriorPrimitive) {
        impl_->appliedScaleFactor = priorScaleFactor;
        impl_->appliedScaleRelStd = priorScaleRelStd;
        impl_->appliedScaleProvenances = priorScaleProvenances;
        impl_->scaleProvenanceHash = priorScaleHash;
        impl_->visitedViewBins = priorViewBins;
        if (std::abs(priorScaleFactor - 1.0) > 1e-6 || priorScaleRelStd > 1e-6) {
            for (int a = 0; a < 3; ++a) {
                const double mid = 0.5 * (impl_->faces[a * 2].coordinate + impl_->faces[a * 2 + 1].coordinate);
                const double half =
                    0.5 * (impl_->faces[a * 2].coordinate - impl_->faces[a * 2 + 1].coordinate) * priorScaleFactor;
                impl_->faces[a * 2].coordinate = mid + half;
                impl_->faces[a * 2 + 1].coordinate = mid - half;
                if (priorScaleRelStd > 1e-6) {
                    const double span = std::max(0.02, 2.0 * half);
                    const double scaleHalfVar = 0.5 * (span * priorScaleRelStd) * (span * priorScaleRelStd);
                    for (int idx : {a * 2, a * 2 + 1}) {
                        const double curVar = 1.0 / std::max(1e-6, impl_->faces[idx].information);
                        const double combVar = curVar + scaleHalfVar;
                        impl_->faces[idx].information = 1.0 / combVar;
                        impl_->faces[idx].minStdFloor =
                            std::max(impl_->faces[idx].minStdFloor, std::sqrt(scaleHalfVar));
                    }
                }
            }
            finalPlaneW *= priorScaleFactor;
            finalPlaneH *= priorScaleFactor;
            finalCylRadius *= priorScaleFactor;
            finalCylHeight *= priorScaleFactor;
        }
    }
    const int planarHeightAxis = isHorizontalPlanar ? 2 : 1;
    const double preEditBoxW = std::max(1e-4, impl_->faces[0].coordinate - impl_->faces[1].coordinate);
    const double preEditBoxH = std::max(1e-4, impl_->faces[planarHeightAxis * 2].coordinate -
                                                  impl_->faces[planarHeightAxis * 2 + 1].coordinate);
    const double preEditMidX = 0.5 * (impl_->faces[0].coordinate + impl_->faces[1].coordinate);
    const double preEditMidH =
        0.5 * (impl_->faces[planarHeightAxis * 2].coordinate + impl_->faces[planarHeightAxis * 2 + 1].coordinate);
    if (hadPriorPrimitive) {
        // Restore ONLY explicit user-authored face hypotheses; automatic missing-evidence unknown markers
        // are allowed to resolve naturally as new surfaces are observed!
        for (int i = 0; i < 6; ++i) {
            if (priorFaces[i].userAuthoredHypothesis) {
                impl_->faces[i].hypothesis = priorFaces[i].hypothesis;
                impl_->faces[i].hypothesisOffset = priorFaces[i].hypothesisOffset;
                impl_->faces[i].userAuthoredHypothesis = true;
                if (priorFaces[i].observability == FaceObservabilityCode::UserAssumed ||
                    priorFaces[i].observability == FaceObservabilityCode::Unknown) {
                    impl_->faces[i].observability = priorFaces[i].observability;
                }
            }
        }
        // Restore manual face trims across refits (preserving >= 1cm thickness per axis)
        for (int i = 0; i < 6; ++i) {
            if (std::abs(priorFaces[i].userTrimOffset) > 1e-6) {
                const int pairIdx = (i % 2 == 0) ? (i + 1) : (i - 1);
                const double proposed = impl_->faces[i].coordinate + priorFaces[i].userTrimOffset;
                if (i % 2 == 0) {
                    impl_->faces[i].coordinate = std::max(impl_->faces[pairIdx].coordinate + 0.01, proposed);
                } else {
                    impl_->faces[i].coordinate = std::min(impl_->faces[pairIdx].coordinate - 0.01, proposed);
                }
                impl_->faces[i].userTrimOffset = priorFaces[i].userTrimOffset;
            }
        }
        // Restore authoritative UserMeasured per-axis spans & precision
        for (int a = 0; a < 3; ++a) {
            const int pIdx = a * 2;
            const int nIdx = a * 2 + 1;
            if (priorFaces[pIdx].observability == FaceObservabilityCode::UserMeasured ||
                priorFaces[nIdx].observability == FaceObservabilityCode::UserMeasured) {
                const double measuredSpan = std::max(0.01, priorFaces[pIdx].coordinate - priorFaces[nIdx].coordinate);
                const double mid = 0.5 * (impl_->faces[pIdx].coordinate + impl_->faces[nIdx].coordinate);
                impl_->faces[pIdx].coordinate = mid + 0.5 * measuredSpan;
                impl_->faces[nIdx].coordinate = mid - 0.5 * measuredSpan;
                if (!priorFaces[pIdx].userAuthoredHypothesis) {
                    impl_->faces[pIdx].observability = FaceObservabilityCode::UserMeasured;
                    // Clear only automatic UnboundedUnknown markers; preserve explicit user-authored hypotheses!
                    impl_->faces[pIdx].hypothesis = FaceHypothesisCode::FlatDefault;
                    impl_->faces[pIdx].hypothesisOffset = 0.0;
                }
                if (!priorFaces[nIdx].userAuthoredHypothesis) {
                    impl_->faces[nIdx].observability = FaceObservabilityCode::UserMeasured;
                    impl_->faces[nIdx].hypothesis = FaceHypothesisCode::FlatDefault;
                    impl_->faces[nIdx].hypothesisOffset = 0.0;
                }
                impl_->faces[pIdx].information = priorFaces[pIdx].information;
                impl_->faces[nIdx].information = priorFaces[nIdx].information;
                impl_->faces[pIdx].minStdFloor = priorFaces[pIdx].minStdFloor;
                impl_->faces[nIdx].minStdFloor = priorFaces[nIdx].minStdFloor;
                const double effectiveSpan = std::max(0.01, measuredSpan + impl_->faces[pIdx].hypothesisOffset +
                                                                impl_->faces[nIdx].hypothesisOffset);
                if (a == 0) {
                    finalCylRadius = 0.5 * effectiveSpan;
                } else if (a == 1) {
                    finalCylHeight = effectiveSpan;
                }
            }
        }
    }
    impl_->fusedFrameCount = std::max(1, priorFusedFrames + 1);
    (void)seedWorldPos;

    FittedShapeSnapshot snap{};
    snap.initialized = true;
    snap.requestedKind = requestedKind;
    snap.detectedKind = chosen;
    snap.samplePointCount = pointCount;
    snap.boxSnapshot = impl_->buildSnapshot();
    snap.hasUnboundedUnknownFace = snap.boxSnapshot.hasUnboundedUnknownFace;

    const bool hasAuthoritativeWidth = impl_->faces[0].observability == FaceObservabilityCode::UserMeasured ||
                                       impl_->faces[1].observability == FaceObservabilityCode::UserMeasured ||
                                       std::abs(impl_->appliedScaleFactor - 1.0) > 1e-6 ||
                                       !impl_->appliedScaleProvenances.empty();

    const double postEditBoxH = isHorizontalPlanar ? snap.boxSnapshot.depthMeters : snap.boxSnapshot.heightMeters;
    const double widthEditRatio = snap.boxSnapshot.widthMeters / preEditBoxW;
    const double heightEditRatio = postEditBoxH / preEditBoxH;

    snap.planeNormalWorld = planeN;
    snap.planeAxisUWorld = planeU;
    snap.planeAxisVWorld = planeV;
    // Uniformly scale intrinsic planar dimensions by the post-edit bounding ratio (including UserMeasured axes,
    // trims, and hypotheses) so tilted planes stay 100% consistent with syncActiveShape() across refits!
    snap.planeWidthMeters = std::max(0.01, finalPlaneW * widthEditRatio);
    snap.planeHeightMeters = std::max(0.01, finalPlaneH * heightEditRatio);
    snap.planeWidthStdMeters = snap.boxSnapshot.widthStdMeters;
    snap.planeHeightStdMeters = isHorizontalPlanar ? snap.boxSnapshot.depthStdMeters : snap.boxSnapshot.heightStdMeters;
    snap.planeThicknessMeters = planeThick;
    snap.planeRmsMeters = planeRms;

    snap.cylinderRadiusMeters = 0.5 * snap.boxSnapshot.widthMeters;
    const double boxRadiusStd = 0.5 * snap.boxSnapshot.widthStdMeters;
    snap.cylinderRadiusStdMeters =
        hasAuthoritativeWidth ? boxRadiusStd : std::max(boxRadiusStd, std::max(0.003, cylRms * 0.6));
    snap.cylinderHeightMeters = snap.boxSnapshot.heightMeters;
    snap.cylinderHeightStdMeters = snap.boxSnapshot.heightStdMeters;
    snap.cylinderCircularityRmsMeters = cylRms;
    snap.boxPerimeterRmsMeters = boxPerimRms;

    switch (chosen) {
    case ShapeKind::Planar: {
        // Map any in-plane face trim/hypothesis center shift along the intrinsic (planeU, planeV) basis
        // so tilted planar surfaces NEVER drift off the real measured plane!
        const double postXMax = impl_->faces[0].coordinate + impl_->faces[0].hypothesisOffset;
        const double postXMin = impl_->faces[1].coordinate - impl_->faces[1].hypothesisOffset;
        const double postHMax =
            impl_->faces[planarHeightAxis * 2].coordinate + impl_->faces[planarHeightAxis * 2].hypothesisOffset;
        const double postHMin =
            impl_->faces[planarHeightAxis * 2 + 1].coordinate - impl_->faces[planarHeightAxis * 2 + 1].hypothesisOffset;
        const double dLocX = 0.5 * (postXMax + postXMin) - preEditMidX;
        const double dLocH = 0.5 * (postHMax + postHMin) - preEditMidH;
        const double pYaw = snap.boxSnapshot.yawRadians;
        const Vec3d wLocalX{std::cos(pYaw), 0.0, -std::sin(pYaw)};
        const Vec3d wLocalH = isHorizontalPlanar ? Vec3d{std::sin(pYaw), 0.0, std::cos(pYaw)} : Vec3d{0.0, 1.0, 0.0};
        const double signU = (dotVec(planeU, wLocalX) >= 0.0) ? 1.0 : -1.0;
        const double signV = (dotVec(planeV, wLocalH) >= 0.0) ? 1.0 : -1.0;
        const double dU = signU * dLocX * (finalPlaneW / preEditBoxW);
        const double dV = signV * dLocH * (finalPlaneH / preEditBoxH);
        snap.centerWorld = {
            planeCenterWorld.x + planeU.x * dU + planeV.x * dV,
            planeCenterWorld.y + planeU.y * dU + planeV.y * dV,
            planeCenterWorld.z + planeU.z * dU + planeV.z * dV,
        };
        snap.yawRadians = snap.boxSnapshot.yawRadians;
        snap.widthMeters = snap.planeWidthMeters;
        snap.heightMeters = snap.planeHeightMeters;
        // Single-sided planar surface (e.g. closed door): depth is unobserved, never fabricated!
        snap.depthMeters = 0.0;
        snap.depthObserved = false;
        snap.widthStdMeters = snap.planeWidthStdMeters;
        snap.heightStdMeters = snap.planeHeightStdMeters;
        snap.depthStdMeters = 0.0;
        break;
    }
    case ShapeKind::Cylinder:
        snap.centerWorld = snap.boxSnapshot.centerWorld;
        snap.yawRadians = snap.boxSnapshot.yawRadians;
        snap.widthMeters = 2.0 * snap.cylinderRadiusMeters;
        snap.heightMeters = snap.cylinderHeightMeters;
        snap.depthMeters = 2.0 * snap.cylinderRadiusMeters;
        snap.depthObserved = true;
        snap.widthStdMeters = 2.0 * snap.cylinderRadiusStdMeters;
        snap.heightStdMeters = snap.cylinderHeightStdMeters;
        snap.depthStdMeters = 2.0 * snap.cylinderRadiusStdMeters;
        break;
    case ShapeKind::Box:
    case ShapeKind::Freeform:
    case ShapeKind::Auto: {
        const bool isHorizSurf = std::abs(planeN.y) >= 0.5;
        const bool missingNormalAxisMeasured =
            isHorizSurf ? (impl_->faces[2].observability == FaceObservabilityCode::UserMeasured ||
                           impl_->faces[3].observability == FaceObservabilityCode::UserMeasured)
                        : (impl_->faces[4].observability == FaceObservabilityCode::UserMeasured ||
                           impl_->faces[5].observability == FaceObservabilityCode::UserMeasured);
        snap.centerWorld = snap.boxSnapshot.centerWorld;
        snap.yawRadians = snap.boxSnapshot.yawRadians;
        snap.widthMeters = snap.boxSnapshot.widthMeters;
        snap.heightMeters = snap.boxSnapshot.heightMeters;
        snap.depthObserved = (!isUnobservedSingleSurface) || missingNormalAxisMeasured;
        snap.depthMeters = snap.depthObserved ? snap.boxSnapshot.depthMeters : 0.0;
        snap.widthStdMeters = snap.boxSnapshot.widthStdMeters;
        snap.heightStdMeters = snap.boxSnapshot.heightStdMeters;
        snap.depthStdMeters = snap.depthObserved ? snap.boxSnapshot.depthStdMeters : 0.0;
        break;
    }
    }

    impl_->activeShape = snap;
    return snap;
}

FittedShapeSnapshot RoomTwinEngineFacade::activeShapeSnapshot() const {
    return impl_->activeShape;
}

namespace {

// Solves A * x = b and computes A^-1 for a small N x N symmetric positive-definite matrix in FP64
// using Gauss-Jordan elimination with partial pivoting.
template <int N> bool invertSymMatrixFP64(const double inA[N][N], double outInv[N][N]) {
    double aug[N][2 * N];
    for (int i = 0; i < N; ++i) {
        for (int j = 0; j < N; ++j) {
            aug[i][j] = inA[i][j];
            aug[i][N + j] = (i == j) ? 1.0 : 0.0;
        }
    }
    for (int col = 0; col < N; ++col) {
        int pivot = col;
        double maxAbs = std::abs(aug[col][col]);
        for (int r = col + 1; r < N; ++r) {
            if (std::abs(aug[r][col]) > maxAbs) {
                maxAbs = std::abs(aug[r][col]);
                pivot = r;
            }
        }
        if (maxAbs < 1e-14) {
            return false;
        }
        if (pivot != col) {
            for (int c = 0; c < 2 * N; ++c) {
                std::swap(aug[col][c], aug[pivot][c]);
            }
        }
        const double diag = aug[col][col];
        for (int c = 0; c < 2 * N; ++c) {
            aug[col][c] /= diag;
        }
        for (int r = 0; r < N; ++r) {
            if (r == col) {
                continue;
            }
            const double factor = aug[r][col];
            for (int c = 0; c < 2 * N; ++c) {
                aug[r][c] -= factor * aug[col][c];
            }
        }
    }
    for (int i = 0; i < N; ++i) {
        for (int j = 0; j < N; ++j) {
            outInv[i][j] = aug[i][N + j];
        }
    }
    return true;
}

double huberWeight(double absResidual, double delta) {
    if (absResidual <= delta || delta <= 1e-9) {
        return 1.0;
    }
    return delta / absResidual;
}

double huberCost(double absResidual, double delta) {
    if (absResidual <= delta || delta <= 1e-9) {
        return 0.5 * absResidual * absResidual;
    }
    return delta * (absResidual - 0.5 * delta);
}

} // namespace

FactorGraphSolveReport
RoomTwinEngineFacade::refineFactorGraphFP64(const FactorGraphFaceObs* faceObs, int32_t faceObsCount,
                                            const FactorGraphLengthObs* lengthObs, int32_t lengthObsCount,
                                            const FactorGraphScaleObs* scaleObs, int32_t scaleObsCount) {
    FactorGraphSolveReport report{};
    if (!impl_->primitiveInitialized) {
        return report;
    }

    // State x = [f0(+X), f1(-X), f2(+Y), f3(-Y), f4(+Z), f5(-Z), deltaScale] in FP64.
    // `impl_->faces` already incorporate `priorAppliedScale`; solving for incremental `deltaScale`
    // relative to `priorAppliedScale` ensures repeated refinements with the same scale observation
    // are strictly idempotent and NEVER compound scale!
    const double priorAppliedScale = std::clamp(impl_->appliedScaleFactor, 0.5, 2.0);
    // Separate retained physical trims from sensor-derived face bounds so FP64 global scale
    // scales only sensor bounds and reapplies physical trims identically to applyScaleCalibration/fitMultiShape!
    double rawFaceCoord[6] = {};
    for (int f = 0; f < 6; ++f) {
        rawFaceCoord[f] = impl_->faces[f].coordinate - impl_->faces[f].userTrimOffset;
    }
    double x[7] = {
        rawFaceCoord[0], rawFaceCoord[1], rawFaceCoord[2], rawFaceCoord[3], rawFaceCoord[4], rawFaceCoord[5], 1.0,
    };

    // Deduplicate scale factors sharing the same physical provenance root (Scale Provenance Graph).
    std::vector<FactorGraphScaleObs> uniqueScales;
    std::set<int32_t> seenRoots;
    for (int32_t i = 0; i < scaleObsCount; ++i) {
        const auto& s = scaleObs[i];
        if (s.provenanceRootHash == 0 || seenRoots.insert(s.provenanceRootHash).second) {
            uniqueScales.push_back(s);
        }
    }

    // Identify retained UserMeasured axes (when no explicit replacement lengthObs is passed for that axis)
    // so global LiDAR scale refinement NEVER distorts or overwrites an authoritative tape/laser dimension!
    bool explicitLengthAxis[3] = {false, false, false};
    for (int32_t k = 0; k < lengthObsCount; ++k) {
        explicitLengthAxis[std::clamp(lengthObs[k].axis, 0, 2)] = true;
    }
    bool retainedManualAxis[3] = {false, false, false};
    double retainedPosCoord[3] = {};
    double retainedNegCoord[3] = {};
    double retainedPosInfo[3] = {};
    double retainedNegInfo[3] = {};
    double retainedPosFloor[3] = {};
    double retainedNegFloor[3] = {};
    double retainedSpanVar[3] = {};
    for (int a = 0; a < 3; ++a) {
        const int pIdx = a * 2;
        const int nIdx = a * 2 + 1;
        if (!explicitLengthAxis[a] && (impl_->faces[pIdx].observability == FaceObservabilityCode::UserMeasured ||
                                       impl_->faces[nIdx].observability == FaceObservabilityCode::UserMeasured)) {
            retainedManualAxis[a] = true;
            retainedPosCoord[a] = impl_->faces[pIdx].coordinate;
            retainedNegCoord[a] = impl_->faces[nIdx].coordinate;
            retainedPosInfo[a] = impl_->faces[pIdx].information;
            retainedNegInfo[a] = impl_->faces[nIdx].information;
            retainedPosFloor[a] = impl_->faces[pIdx].minStdFloor;
            retainedNegFloor[a] = impl_->faces[nIdx].minStdFloor;
            const double pStd = impl_->faces[pIdx].stdDev();
            const double nStd = impl_->faces[nIdx].stdDev();
            retainedSpanVar[a] = pStd * pStd + nStd * nStd;
        }
    }

    // Snapshot baseline face precision before solving so repeated empty-observation FP64 solves
    // preserve the exact baseline measurement covariance instead of recursively weakening prior information!
    for (int f = 0; f < 6; ++f) {
        if (!impl_->faces[f].hasFP64Baseline) {
            impl_->faces[f].fp64BaselineInfo = std::max(1.0 / (0.045 * 0.045), impl_->faces[f].information);
            impl_->faces[f].fp64BaselineScale = priorAppliedScale;
            impl_->faces[f].hasFP64Baseline = true;
        }
    }

    auto assemble = [&](const double state[7], double H[7][7], double g[7], double& totalCost, int32_t& outliers) {
        for (int i = 0; i < 7; ++i) {
            g[i] = 0.0;
            for (int j = 0; j < 7; ++j) {
                H[i][j] = 0.0;
            }
        }
        totalCost = 0.0;
        outliers = 0;

        auto addFactor = [&](const double J[7], double r, double invVar, double huberDelta) {
            const double absR = std::abs(r);
            const double hw = huberWeight(absR, huberDelta);
            if (hw < 0.999) {
                outliers += 1;
            }
            const double w = invVar * hw;
            totalCost += invVar * huberCost(absR, huberDelta);
            for (int i = 0; i < 7; ++i) {
                if (J[i] == 0.0) {
                    continue;
                }
                g[i] += w * J[i] * r;
                for (int j = i; j < 7; ++j) {
                    if (J[j] != 0.0) {
                        H[i][j] += w * J[i] * J[j];
                    }
                }
            }
        };

        // 1. Gauge/prior on baseline face precision (transformed to current scale frame without recursive halving).
        for (int f = 0; f < 6; ++f) {
            double J[7] = {};
            J[f] = 1.0;
            const double scaleRatio = priorAppliedScale / std::max(0.1, impl_->faces[f].fp64BaselineScale);
            const double priorInfo = std::max(1e-6, impl_->faces[f].fp64BaselineInfo / (scaleRatio * scaleRatio));
            addFactor(J, state[f] - rawFaceCoord[f], priorInfo, 1e6);
        }
        // Scale prior: when replacement scale observations are provided, anchor the LiDAR baseline prior to
        // absolute sensor scale 1.0 (in incremental coordinates); when NO scale observations are supplied,
        // retain the already-applied calibration (delta = 1.0) so empty-observation FP64 refinement never
        // silently erases an accepted ruler calibration!
        {
            double J[7] = {};
            J[6] = 1.0;
            if (uniqueScales.empty() && std::abs(priorAppliedScale - 1.0) > 1e-6) {
                const double retainedSigma =
                    std::max(0.0005, impl_->appliedScaleRelStd > 1e-6 ? impl_->appliedScaleRelStd : 0.015);
                addFactor(J, state[6] - 1.0, 1.0 / (retainedSigma * retainedSigma), 1e6);
            } else {
                const double targetBaselineDelta = 1.0 / priorAppliedScale;
                const double baselineSigma = 0.015 / priorAppliedScale;
                addFactor(J, state[6] - targetBaselineDelta, 1.0 / (baselineSigma * baselineSigma), 1e6);
            }
        }

        // 2. Multi-view face observation factors (Huber robust loss down-weights shadow & edge-bleed outliers!).
        for (int32_t k = 0; k < faceObsCount; ++k) {
            const int f = std::clamp(faceObs[k].faceIndex, 0, 5);
            const double sigma = std::max(0.001, faceObs[k].stdDevMeters);
            const double delta = std::max(0.004, faceObs[k].huberDeltaMeters);
            double J[7] = {};
            J[f] = 1.0;
            addFactor(J, state[f] - (faceObs[k].measuredCoordMeters - impl_->faces[f].userTrimOffset),
                      1.0 / (sigma * sigma), delta);
        }

        // 3. Authoritative manual ruler / tape / laser length factors: r = s * (f_pos - f_neg) + trimDelta - L_meas.
        for (int32_t k = 0; k < lengthObsCount; ++k) {
            const int axis = std::clamp(lengthObs[k].axis, 0, 2);
            const int posIdx = axis * 2;
            const int negIdx = axis * 2 + 1;
            const double sigma = std::max(0.0003, lengthObs[k].stdDevMeters);
            const double span = state[posIdx] - state[negIdx];
            const double trimDelta = impl_->faces[posIdx].userTrimOffset - impl_->faces[negIdx].userTrimOffset;
            const double r = state[6] * span + trimDelta - lengthObs[k].measuredLengthMeters;
            double J[7] = {};
            J[posIdx] = state[6];
            J[negIdx] = -state[6];
            J[6] = span;
            addFactor(J, r, 1.0 / (sigma * sigma), 0.04);
        }

        // 4. Calibrated ruler / visual quad global scale factors (incremental relative to already-applied scale!).
        for (const auto& s : uniqueScales) {
            const double targetDeltaScale = s.measuredScale / priorAppliedScale;
            const double sigma = std::max(0.0005, (s.measuredScale * s.relativeStdDev) / priorAppliedScale);
            double J[7] = {};
            J[6] = 1.0;
            addFactor(J, state[6] - targetDeltaScale, 1.0 / (sigma * sigma), 0.08);
        }

        // Symmetrize H
        for (int i = 0; i < 7; ++i) {
            for (int j = 0; j < i; ++j) {
                H[i][j] = H[j][i];
            }
        }
    };

    double H[7][7], g[7];
    double cost = 0.0;
    int32_t outliers = 0;
    assemble(x, H, g, cost, outliers);
    report.initialCost = cost;

    double lambda = 1e-4;
    int32_t iters = 0;
    for (int iter = 0; iter < 24; ++iter) {
        iters = iter + 1;
        double damped[7][7];
        for (int i = 0; i < 7; ++i) {
            for (int j = 0; j < 7; ++j) {
                damped[i][j] = H[i][j] + ((i == j) ? lambda * std::max(1.0, H[i][i]) : 0.0);
            }
        }
        double invDamped[7][7];
        if (!invertSymMatrixFP64<7>(damped, invDamped)) {
            lambda *= 10.0;
            continue;
        }
        double dx[7] = {};
        double stepNorm = 0.0;
        for (int i = 0; i < 7; ++i) {
            for (int j = 0; j < 7; ++j) {
                dx[i] -= invDamped[i][j] * g[j];
            }
            stepNorm += dx[i] * dx[i];
        }

        double cand[7];
        for (int i = 0; i < 7; ++i) {
            cand[i] = x[i] + dx[i];
        }
        cand[6] = std::clamp(cand[6], 0.65, 1.45);

        double candH[7][7], candG[7];
        double candCost = 0.0;
        int32_t candOutliers = 0;
        assemble(cand, candH, candG, candCost, candOutliers);
        if (candCost <= cost + 1e-12) {
            for (int i = 0; i < 7; ++i) {
                x[i] = cand[i];
                g[i] = candG[i];
                for (int j = 0; j < 7; ++j) {
                    H[i][j] = candH[i][j];
                }
            }
            cost = candCost;
            outliers = candOutliers;
            lambda = std::max(1e-7, lambda * 0.35);
            if (std::sqrt(stepNorm) < 1e-7) {
                report.converged = true;
                break;
            }
        } else {
            lambda = std::min(1e4, lambda * 4.0);
        }
    }

    // Extract analytical marginal covariance Sigma_x = (J^T W J)^-1 at the converged solution.
    double cov[7][7] = {};
    if (!invertSymMatrixFP64<7>(H, cov)) {
        for (int i = 0; i < 7; ++i) {
            cov[i][i] = 1.0 / std::max(1e-6, H[i][i]);
        }
    }

    // Propagate covariance to physical scaled dimensions g_a(x) = s * (f_{2a} - f_{2a+1}) via J_g * Sigma_x * J_g^T!
    double Jdim[3][7] = {};
    for (int a = 0; a < 3; ++a) {
        Jdim[a][a * 2] = x[6];
        Jdim[a][a * 2 + 1] = -x[6];
        Jdim[a][6] = x[a * 2] - x[a * 2 + 1];
    }
    double dimCov[3][3] = {};
    for (int r = 0; r < 3; ++r) {
        for (int c = 0; c < 3; ++c) {
            double sum = 0.0;
            for (int i = 0; i < 7; ++i) {
                if (Jdim[r][i] == 0.0) {
                    continue;
                }
                for (int j = 0; j < 7; ++j) {
                    if (Jdim[c][j] != 0.0) {
                        sum += Jdim[r][i] * cov[i][j] * Jdim[c][j];
                    }
                }
            }
            dimCov[r][c] = sum;
        }
    }

    // If new face observations arrived in this solve, fold their refined precision into the stored baseline
    // for those observed faces so future empty-observation re-solves retain the improved accuracy cleanly!
    bool faceReceivedObs[6] = {};
    for (int32_t k = 0; k < faceObsCount; ++k) {
        faceReceivedObs[std::clamp(faceObs[k].faceIndex, 0, 5)] = true;
    }
    for (int f = 0; f < 6; ++f) {
        if (faceReceivedObs[f]) {
            impl_->faces[f].fp64BaselineInfo = std::max(1.0 / (0.045 * 0.045), 1.0 / std::max(1e-8, cov[f][f]));
            impl_->faces[f].fp64BaselineScale = priorAppliedScale;
            impl_->faces[f].hasFP64Baseline = true;
        }
    }

    // Write refined scaled coordinates & full propagated dimensional variance (including scale uncertainty
    // and cross-face covariance from dimCov) back into the active primitive so downstream slot fit matches report!
    for (int a = 0; a < 3; ++a) {
        if (retainedManualAxis[a]) {
            // Preserve authoritative physical tape/laser measurement & uncertainty unchanged by global LiDAR scaling.
            impl_->faces[a * 2].coordinate = retainedPosCoord[a];
            impl_->faces[a * 2 + 1].coordinate = retainedNegCoord[a];
            impl_->faces[a * 2].information = retainedPosInfo[a];
            impl_->faces[a * 2 + 1].information = retainedNegInfo[a];
            impl_->faces[a * 2].minStdFloor = retainedPosFloor[a];
            impl_->faces[a * 2 + 1].minStdFloor = retainedNegFloor[a];
            for (int other = 0; other < 3; ++other) {
                dimCov[a][other] = (other == a) ? retainedSpanVar[a] : 0.0;
                dimCov[other][a] = (other == a) ? retainedSpanVar[a] : 0.0;
            }
            continue;
        }
        const double mid = 0.5 * (x[a * 2] + x[a * 2 + 1]);
        const double scaledHalf = std::max(0.005, 0.5 * x[6] * (x[a * 2] - x[a * 2 + 1]));
        const double scaledPos = mid + scaledHalf + impl_->faces[a * 2].userTrimOffset;
        const double scaledNeg = mid - scaledHalf + impl_->faces[a * 2 + 1].userTrimOffset;
        if (scaledPos - scaledNeg >= 0.01) {
            impl_->faces[a * 2].coordinate = scaledPos;
            impl_->faces[a * 2 + 1].coordinate = scaledNeg;
        } else {
            const double cMid = 0.5 * (scaledPos + scaledNeg);
            impl_->faces[a * 2].coordinate = cMid + 0.005;
            impl_->faces[a * 2 + 1].coordinate = cMid - 0.005;
        }
        // buildSnapshot computes axisStd = hypot(posStd, negStd); set each face's variance to 0.5 * dimCov[a][a]!
        const double perFaceVar = std::max(1e-8, 0.5 * dimCov[a][a]);
        const double perFaceStd = std::sqrt(perFaceVar);
        impl_->faces[a * 2].information = 1.0 / perFaceVar;
        impl_->faces[a * 2 + 1].information = 1.0 / perFaceVar;
        impl_->faces[a * 2].minStdFloor = perFaceStd;
        impl_->faces[a * 2 + 1].minStdFloor = perFaceStd;
    }
    impl_->appliedScaleFactor *= x[6];
    for (const auto& s : uniqueScales) {
        if (s.provenanceRootHash != 0) {
            impl_->appliedScaleProvenances.insert(s.provenanceRootHash);
        }
    }

    report.iterations = iters;
    report.finalCost = cost;
    report.estimatedScale = impl_->appliedScaleFactor;
    report.scaleStdDev = std::sqrt(std::max(0.0, cov[6][6])) * priorAppliedScale;
    impl_->appliedScaleRelStd = report.scaleStdDev / std::max(0.5, impl_->appliedScaleFactor);
    report.widthMeters = std::max(0.01, impl_->faces[0].coordinate - impl_->faces[1].coordinate);
    report.heightMeters = std::max(0.01, impl_->faces[2].coordinate - impl_->faces[3].coordinate);
    report.depthMeters = std::max(0.01, impl_->faces[4].coordinate - impl_->faces[5].coordinate);
    report.widthStdMeters = std::sqrt(std::max(0.0, dimCov[0][0]));
    report.heightStdMeters = std::sqrt(std::max(0.0, dimCov[1][1]));
    report.depthStdMeters = std::sqrt(std::max(0.0, dimCov[2][2]));
    report.covWidthHeightMetersSq = dimCov[0][1];
    report.covWidthDepthMetersSq = dimCov[0][2];
    report.outlierCount = outliers;
    return report;
}

PrimitiveBoxSnapshot RoomTwinEngineFacade::activePrimitiveSnapshot() const {
    return impl_->buildSnapshot();
}

} // namespace roomtwin::geometry
