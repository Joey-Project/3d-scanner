#pragma once

#include <cstdint>
#include <memory>

namespace roomtwin::geometry {

struct Vec3d {
    double x = 0.0;
    double y = 0.0;
    double z = 0.0;
};

struct Quatd {
    double x = 0.0;
    double y = 0.0;
    double z = 0.0;
    double w = 1.0;
};

struct Pose4DoF {
    double tx = 0.0;
    double ty = 0.0;
    double tz = 0.0;
    double yawRadians = 0.0;
};

struct GravityCorrectionState {
    bool correctionModeEnabled = false;
    double pitchOffsetRadians = 0.0;
    double rollOffsetRadians = 0.0;
};

enum class FitDecisionCode : int32_t { Pass = 0, Fail = 1, MarginalNeedsRemeasure = 2, BlockedByUnknown = 3 };

struct FitAssessment {
    FitDecisionCode decision = FitDecisionCode::BlockedByUnknown;
    double expectedClearanceMeters = 0.0;
    double clearanceStdDevMeters = 0.0;
    double passProbability = 0.0;
    double dominantVarianceShareSlot = 0.5;
};

// Thin Pimpl facade exposed to Swift via native C++20 interoperability.
class RoomTwinEngineFacade {
public:
    RoomTwinEngineFacade();
    ~RoomTwinEngineFacade();
    RoomTwinEngineFacade(const RoomTwinEngineFacade&) = default;
    RoomTwinEngineFacade& operator=(const RoomTwinEngineFacade&) = default;
    RoomTwinEngineFacade(RoomTwinEngineFacade&&) noexcept = default;
    RoomTwinEngineFacade& operator=(RoomTwinEngineFacade&&) noexcept = default;

    static RoomTwinEngineFacade create();

    void setGravityCorrectionMode(bool enabled);
    bool isGravityCorrectionModeEnabled() const;
    void setGravityManualOffsets(double pitchOffsetRadians, double rollOffsetRadians);
    void applyGravityManualDelta(double deltaPitchRadians, double deltaRollRadians);
    void resetGravityOffsets();
    GravityCorrectionState gravityState() const;

    Quatd computeLevelingQuaternion(Vec3d measuredGravityDown) const;
    Pose4DoF projectTo4DoF(Vec3d position, Quatd orientation) const;
    FitAssessment evaluateClearance1D(double slotWidthMeters, double slotStdMeters, double objectWidthMeters,
                                      double objectStdMeters, double covarianceMetersSq, double requiredMarginMeters,
                                      bool hasUnboundedUnknownSurface, double passThresholdProbability) const;

private:
    struct Impl;
    std::shared_ptr<Impl> impl_;
};

} // namespace roomtwin::geometry
