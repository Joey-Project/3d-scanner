import CoreMotion
import Foundation
import RoomTwinCore
import simd

/// Non-isolated CoreMotion recorder running safely on a dedicated background OperationQueue.
/// Kept completely outside `@MainActor` so Swift 6 never injects main-executor assertions into
/// CoreMotion's background callback.
public final class IMURecorder: @unchecked Sendable {
    private let motionManager = CMMotionManager()
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.roomtwin.imu"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInteractive
        return q
    }()
    private let lock = NSLock()
    private var ring: [IMUSampleRecord] = []
    private var latestGravity: SIMD3<Double> = SIMD3<Double>(0, -1, 0)
    private var latestGyroMagnitude: Double = 0.0
    private let maxSamples: Int

    public init(maxSamples: Int = 400) {
        self.maxSamples = maxSamples
    }

    public func start(hz: Double = 100.0) {
        guard motionManager.isDeviceMotionAvailable else { return }
        motionManager.deviceMotionUpdateInterval = 1.0 / max(10.0, hz)
        motionManager.startDeviceMotionUpdates(to: queue) { [weak self] motion, _ in
            guard let self, let motion else { return }
            let sample = IMUSampleRecord(
                timestampSeconds: motion.timestamp,
                accelX: Float(motion.userAcceleration.x),
                accelY: Float(motion.userAcceleration.y),
                accelZ: Float(motion.userAcceleration.z),
                gyroX: Float(motion.rotationRate.x),
                gyroY: Float(motion.rotationRate.y),
                gyroZ: Float(motion.rotationRate.z),
                gravityX: Float(motion.gravity.x),
                gravityY: Float(motion.gravity.y),
                gravityZ: Float(motion.gravity.z)
            )
            let grav = SIMD3<Double>(motion.gravity.x, motion.gravity.y, motion.gravity.z)
            let gyroMag = sqrt(
                motion.rotationRate.x * motion.rotationRate.x + motion.rotationRate.y * motion.rotationRate.y + motion.rotationRate.z
                    * motion.rotationRate.z
            )
            self.lock.lock()
            self.ring.append(sample)
            if self.ring.count > self.maxSamples {
                self.ring.removeFirst(self.ring.count - self.maxSamples)
            }
            self.latestGravity = grav
            self.latestGyroMagnitude = gyroMag
            self.lock.unlock()
        }
    }

    public func stop() {
        motionManager.stopDeviceMotionUpdates()
    }

    public func snapshot() -> (samples: [IMUSampleRecord], gravityDown: SIMD3<Double>, gyroMagnitude: Double) {
        lock.lock()
        defer { lock.unlock() }
        return (ring, latestGravity, latestGyroMagnitude)
    }
}
