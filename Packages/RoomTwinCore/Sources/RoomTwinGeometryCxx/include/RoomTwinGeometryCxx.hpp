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

enum class FaceIndex : int32_t {
    RightPosX = 0,
    LeftNegX = 1,
    TopPosY = 2,
    BottomNegY = 3,
    FrontPosZ = 4,
    BackNegZ = 5
};

enum class FaceObservabilityCode : int32_t {
    Unknown = 0,
    Inferred = 1,
    Observed = 2,
    UserMeasured = 3,
    UserAssumed = 4
};

enum class FaceHypothesisCode : int32_t { FlatDefault = 0, Recessed = 1, Protruding = 2, UnboundedUnknown = 3 };

struct FaceStateSnapshot {
    FaceIndex face = FaceIndex::FrontPosZ;
    FaceObservabilityCode observability = FaceObservabilityCode::Inferred;
    FaceHypothesisCode hypothesis = FaceHypothesisCode::FlatDefault;
    double coordinateMeters = 0.0; // local-frame signed plane coord
    double stdDevMeters = 0.035;
    double hypothesisOffsetMeters = 0.0;
    int32_t observationCount = 0;
};

struct FlatnessAssessment {
    int32_t sampleCount = 0;
    double maxProtrusionMeters = 0.0;
    double maxRecessMeters = 0.0;
    double rmsMeters = 0.0;
    bool hasSignificantBump = false;
};

struct PrimitiveBoxSnapshot {
    bool initialized = false;
    Vec3d centerWorld{};
    double yawRadians = 0.0;
    double widthMeters = 0.0;
    double heightMeters = 0.0;
    double depthMeters = 0.0;
    double widthStdMeters = 0.04;
    double heightStdMeters = 0.04;
    double depthStdMeters = 0.04;
    int32_t fusedFrameCount = 0;
    int32_t distinctViewBins = 0;
    bool hasUnboundedUnknownFace = false;
    double appliedScaleFactor = 1.0;
    int32_t scaleProvenanceHash = 0;
    FaceStateSnapshot faceRight{};
    FaceStateSnapshot faceLeft{};
    FaceStateSnapshot faceTop{};
    FaceStateSnapshot faceBottom{};
    FaceStateSnapshot faceFront{};
    FaceStateSnapshot faceBack{};
};

// Thin Pimpl facade exposed to Swift via native C++20 interoperability.
// Heavy solver headers (Eigen/Ceres in S1+) remain strictly hidden inside .cpp files.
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

    // Computes right-handed world-Y-up leveling quaternion from measured gravity vector
    // plus any active manual gravity calibration offsets.
    Quatd computeLevelingQuaternion(Vec3d measuredGravityDown) const;

    // Projects a 6-DoF pose into gravity-locked 4-DoF (X, Y, Z, Yaw) for intuitive
    // translucent overlay alignment.
    Pose4DoF projectTo4DoF(Vec3d position, Quatd orientation) const;

    // Evaluates 1D clearance with shared-scale covariance and unknown-surface blocking.
    FitAssessment evaluateClearance1D(double slotWidthMeters, double slotStdMeters, double objectWidthMeters,
                                      double objectStdMeters, double covarianceMetersSq, double requiredMarginMeters,
                                      bool hasUnboundedUnknownSurface, double passThresholdProbability) const;

    // --- S1 Incremental Single-Object Primitive Engine (Fast Loop < 5ms) ---

    void resetActivePrimitive();
    void initializeActivePrimitive(Vec3d centerWorld, double yawRadians, Vec3d initialExtentsMeters);

    // Fuses a batch of world-space Focus-ROI depth points into the active 4-DoF box primitive.
    // Only updates faces visible from `cameraWorldPos`; unviewed faces stay Inferred/Unknown.
    PrimitiveBoxSnapshot ingestDepthPoints(const Vec3d* worldPoints, int32_t pointCount, Vec3d cameraWorldPos,
                                           double depthNoiseMeters);

    // Injects a manual ruler / tape / laser measurement along axis (0=Width, 1=Height, 2=Depth).
    PrimitiveBoxSnapshot applyManualDimension(int32_t axis, double measuredMeters, double instrumentStdMeters);

    // Sets a hypothesis on any face (e.g. cabinet back: FlatDefault / Recessed / Protruding / UnboundedUnknown).
    PrimitiveBoxSnapshot setFaceHypothesis(FaceIndex face, FaceHypothesisCode hypothesis, double offsetMeters);

    // Interactively trims a face inward/outward to strip sticky wall/desk/floor geometry.
    PrimitiveBoxSnapshot trimFace(FaceIndex face, double deltaMeters);

    // Applies a calibrated ruler/stationery scale factor with provenance deduplication so
    // multiple tools calibrated from the same master ruler never double-count independent scale evidence.
    PrimitiveBoxSnapshot applyScaleCalibration(double scaleFactor, double relativeScaleStd, int32_t provenanceRootHash);

    // Gravity-locked 4-DoF manual relocalization shift (translucent overlay alignment).
    PrimitiveBoxSnapshot shiftPrimitive4DoF(double deltaXWorld, double deltaYWorld, double deltaZWorld,
                                            double deltaYawRadians);

    // Evaluates signed out-of-plane flatness residuals (protrusions / recesses) on a face.
    FlatnessAssessment evaluateFaceFlatness(FaceIndex face, const Vec3d* worldPoints, int32_t pointCount) const;

    PrimitiveBoxSnapshot activePrimitiveSnapshot() const;

private:
    struct Impl;
    std::shared_ptr<Impl> impl_;
};

} // namespace roomtwin::geometry
