#include "RoomTwinGeometryCxx.hpp"

#include <algorithm>
#include <cmath>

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

} // namespace

struct RoomTwinEngineFacade::Impl {
    GravityCorrectionState gravity{};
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

} // namespace roomtwin::geometry
