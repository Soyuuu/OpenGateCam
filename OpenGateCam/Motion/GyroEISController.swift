import CoreMedia
import CoreMotion
import Foundation
import simd
import UIKit

// MARK: - Live Gyro-EIS Preset

enum GyroEISLevel: String, CaseIterable, Identifiable, Sendable {
    case off
    case light
    case medium
    case strong

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: return "Off"
        case .light: return "Light (5%)"
        case .medium: return "Medium (10%)"
        case .strong: return "Strong (15%)"
        }
    }

    var shortBadge: String {
        switch self {
        case .off: return "OFF"
        case .light: return "5%"
        case .medium: return "10%"
        case .strong: return "15%"
        }
    }

    var uvScale: Float {
        switch self {
        case .off: return 1.00
        case .light: return 0.95
        case .medium: return 0.90
        case .strong: return 0.85
        }
    }

    /// Low-pass SLERP factor (lower = smoother, heavier stabilization).
    var smoothingAlpha: Float {
        switch self {
        case .off: return 1.0
        case .light: return 0.22
        case .medium: return 0.14
        case .strong: return 0.08
        }
    }

    var isActive: Bool {
        self != .off
    }
}

// MARK: - Axis Calibration Configuration (Persisted per Orientation)

struct AxisSignConfig: Codable, Equatable, Sendable {
    var pitchSign: Float
    var yawSign: Float
    var rollSign: Float
    var swapPitchYaw: Bool

    static let defaultLandscapeRight = AxisSignConfig(
        pitchSign: 1.0,
        yawSign: 1.0,
        rollSign: 1.0,
        swapPitchYaw: true
    )

    static let defaultLandscapeLeft = AxisSignConfig(
        pitchSign: -1.0,
        yawSign: -1.0,
        rollSign: 1.0,
        swapPitchYaw: true
    )
}

// MARK: - IMU Ring Buffer Sample

struct IMUMotionSample: Sendable {
    /// Host clock seconds (`CMDeviceMotion.timestamp`, same clock as `CMClockGetHostTimeClock()`).
    let timestamp: Double
    let quaternion: simd_quatf
    /// Rad/s from CoreMotion `rotationRate`.
    let rotationRate: SIMD3<Double>
    /// Total acceleration in g (`gravity + userAcceleration`).
    let totalAcceleration: SIMD3<Double>
}

// MARK: - GyroEISController (100 Hz CoreMotion + SLERP + Homography)

final class GyroEISController {
    private let motionManager = CMMotionManager()
    private let motionQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.opengatecam.coremotion"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInteractive
        return q
    }()

    private let lock = NSLock()
    private let bufferCapacity = 512
    private var ringBuffer: [IMUMotionSample] = []
    private var ringWriteIndex = 0
    private var ringCount = 0

    private var smoothedQuaternion: simd_quatf?
    private var currentLevel: GyroEISLevel = .off
    private var isLandscapeLeft: Bool = false

    private var landscapeRightAxis: AxisSignConfig
    private var landscapeLeftAxis: AxisSignConfig

    /// Optional live stream hook for GCSVLogger.
    var onNewMotionSample: ((IMUMotionSample) -> Void)?

    private static let rightAxisKey = "opengatecam.eis.axis.landscapeRight"
    private static let leftAxisKey = "opengatecam.eis.axis.landscapeLeft"

    init() {
        self.landscapeRightAxis = Self.loadAxisConfig(
            forKey: Self.rightAxisKey,
            fallback: .defaultLandscapeRight
        )
        self.landscapeLeftAxis = Self.loadAxisConfig(
            forKey: Self.leftAxisKey,
            fallback: .defaultLandscapeLeft
        )
        self.ringBuffer.reserveCapacity(bufferCapacity)
    }

    // MARK: - Lifecycle

    func startUpdates() {
        guard motionManager.isDeviceMotionAvailable, !motionManager.isDeviceMotionActive else { return }
        motionManager.deviceMotionUpdateInterval = 0.01 // 100 Hz
        motionManager.startDeviceMotionUpdates(
            using: .xArbitraryZVertical,
            to: motionQueue
        ) { [weak self] motion, _ in
            guard let self, let motion else { return }
            self.ingest(motion: motion)
        }
    }

    func stopUpdates() {
        guard motionManager.isDeviceMotionActive else { return }
        motionManager.stopDeviceMotionUpdates()
        lock.lock()
        smoothedQuaternion = nil
        lock.unlock()
    }

    // MARK: - Configuration

    func setLevel(_ level: GyroEISLevel) {
        lock.lock()
        let changed = currentLevel != level
        currentLevel = level
        if changed {
            smoothedQuaternion = nil
        }
        lock.unlock()
    }

    func setInterfaceOrientation(_ orientation: UIInterfaceOrientation) {
        lock.lock()
        let left = (orientation == .landscapeLeft)
        if isLandscapeLeft != left {
            isLandscapeLeft = left
            smoothedQuaternion = nil
        }
        lock.unlock()
    }

    func axisConfig(forLandscapeLeft isLeft: Bool) -> AxisSignConfig {
        lock.lock()
        defer { lock.unlock() }
        return isLeft ? landscapeLeftAxis : landscapeRightAxis
    }

    func updateAxisConfig(_ config: AxisSignConfig, forLandscapeLeft isLeft: Bool) {
        lock.lock()
        if isLeft {
            landscapeLeftAxis = config
        } else {
            landscapeRightAxis = config
        }
        smoothedQuaternion = nil
        lock.unlock()

        let key = isLeft ? Self.leftAxisKey : Self.rightAxisKey
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    // MARK: - Ingestion & Query (for GCSVLogger Pre-Roll)

    private func ingest(motion: CMDeviceMotion) {
        let q = motion.attitude.quaternion
        let quat = simd_quatf(ix: Float(q.x), iy: Float(q.y), iz: Float(q.z), r: Float(q.w))
        let rr = motion.rotationRate
        let g = motion.gravity
        let ua = motion.userAcceleration

        let sample = IMUMotionSample(
            timestamp: motion.timestamp,
            quaternion: simd_normalize(quat),
            rotationRate: SIMD3<Double>(rr.x, rr.y, rr.z),
            totalAcceleration: SIMD3<Double>(g.x + ua.x, g.y + ua.y, g.z + ua.z)
        )

        lock.lock()
        if ringBuffer.count < bufferCapacity {
            ringBuffer.append(sample)
        } else {
            ringBuffer[ringWriteIndex] = sample
        }
        ringWriteIndex = (ringWriteIndex + 1) % bufferCapacity
        ringCount = min(ringCount + 1, bufferCapacity)
        let callback = onNewMotionSample
        lock.unlock()

        callback?(sample)
    }

    /// Returns chronologically sorted IMU samples within `[startTime, endTime]` (used for 200 ms GCSV pre-roll).
    func samples(from startTime: Double, to endTime: Double) -> [IMUMotionSample] {
        lock.lock()
        let snapshot = ringBuffer
        lock.unlock()

        return snapshot
            .filter { $0.timestamp >= startTime && $0.timestamp <= endTime }
            .sorted { $0.timestamp < $1.timestamp }
    }

    // MARK: - Frame-Synced Homography Calculation

    /// Computes normalized UV-space homography `H = K * R_comp * inverse(K)` for a video frame.
    func homographyForFrame(
        ptsSeconds: Double,
        frameWidth: Int,
        frameHeight: Int,
        horizontalFOVDegrees: Float,
        intrinsicMatrix: simd_float3x3?
    ) -> (homography: simd_float3x3, uvScale: Float) {
        lock.lock()
        let level = currentLevel
        guard level.isActive, !ringBuffer.isEmpty else {
            lock.unlock()
            return (matrix_identity_float3x3, 1.0)
        }

        let qRaw = interpolateQuaternionLocked(at: ptsSeconds)
        let axisCfg = isLandscapeLeft ? landscapeLeftAxis : landscapeRightAxis

        let qSmooth: simd_quatf
        if let prev = smoothedQuaternion {
            qSmooth = simd_slerp(prev, qRaw, level.smoothingAlpha)
        } else {
            qSmooth = qRaw
        }
        smoothedQuaternion = qSmooth
        lock.unlock()

        // Compensation rotation: difference between intentional smooth path and instantaneous shake
        let qComp = simd_normalize(simd_inverse(qSmooth) * qRaw)

        // Convert to Euler angles, apply per-orientation axis sign mapping, and clamp to prevent black borders
        let rawEuler = Self.eulerAngles(from: qComp)
        var pitch = axisCfg.swapPitchYaw ? rawEuler.y : rawEuler.x
        var yaw = axisCfg.swapPitchYaw ? rawEuler.x : rawEuler.y
        var roll = rawEuler.z

        pitch *= axisCfg.pitchSign
        yaw *= axisCfg.yawSign
        roll *= axisCfg.rollSign

        let fovRad = max(20.0, min(130.0, horizontalFOVDegrees)) * (.pi / 180.0)
        let marginRatio = (1.0 - level.uvScale) * 0.5
        // Safe angular limits derived from crop margin and camera FOV
        let maxYawRad = atan(marginRatio * 1.65 * tan(fovRad * 0.5))
        let aspect = Float(max(1, frameWidth)) / Float(max(1, frameHeight))
        let maxPitchRad = maxYawRad / max(aspect, 1.0)
        let maxRollRad = marginRatio * 0.85

        yaw = max(-maxYawRad, min(maxYawRad, yaw))
        pitch = max(-maxPitchRad, min(maxPitchRad, pitch))
        roll = max(-maxRollRad, min(maxRollRad, roll))

        let clampedRot = Self.rotationMatrix(pitch: pitch, yaw: yaw, roll: roll)

        // Build normalized UV intrinsics K (mapping [0..1] UV to camera rays)
        let w = Float(max(1, frameWidth))
        let h = Float(max(1, frameHeight))
        let fxNorm: Float
        let fyNorm: Float
        let cxNorm: Float
        let cyNorm: Float

        if let k = intrinsicMatrix, k.columns.0.x > 1.0, k.columns.1.y > 1.0 {
            fxNorm = k.columns.0.x / w
            fyNorm = k.columns.1.y / h
            cxNorm = k.columns.2.x / w
            cyNorm = k.columns.2.y / h
        } else {
            let fPixels = (w * 0.5) / max(tan(fovRad * 0.5), 0.1)
            fxNorm = fPixels / w
            fyNorm = fPixels / h
            cxNorm = 0.5
            cyNorm = 0.5
        }

        let K = simd_float3x3(columns: (
            SIMD3<Float>(fxNorm, 0, 0),
            SIMD3<Float>(0, fyNorm, 0),
            SIMD3<Float>(cxNorm, cyNorm, 1)
        ))
        let KInv = simd_float3x3(columns: (
            SIMD3<Float>(1.0 / fxNorm, 0, 0),
            SIMD3<Float>(0, 1.0 / fyNorm, 0),
            SIMD3<Float>(-cxNorm / fxNorm, -cyNorm / fyNorm, 1)
        ))

        let homography = K * clampedRot * KInv
        return (homography, level.uvScale)
    }

    // MARK: - Interpolation & Math Helpers

    private func interpolateQuaternionLocked(at timestamp: Double) -> simd_quatf {
        var before: IMUMotionSample?
        var after: IMUMotionSample?

        for sample in ringBuffer {
            if sample.timestamp <= timestamp {
                if before == nil || sample.timestamp > before!.timestamp {
                    before = sample
                }
            } else {
                if after == nil || sample.timestamp < after!.timestamp {
                    after = sample
                }
            }
        }

        if let b = before, let a = after {
            let span = a.timestamp - b.timestamp
            if span > 1e-6 {
                let t = Float(max(0.0, min(1.0, (timestamp - b.timestamp) / span)))
                return simd_slerp(b.quaternion, a.quaternion, t)
            }
            return b.quaternion
        }
        return before?.quaternion ?? after?.quaternion ?? simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    }

    private static func eulerAngles(from q: simd_quatf) -> SIMD3<Float> {
        let x = q.imag.x
        let y = q.imag.y
        let z = q.imag.z
        let w = q.real

        let sinrCosp = 2.0 * (w * x + y * z)
        let cosrCosp = 1.0 - 2.0 * (x * x + y * y)
        let pitch = atan2(sinrCosp, cosrCosp)

        let sinp = 2.0 * (w * y - z * x)
        let yaw = abs(sinp) >= 1.0 ? copysign(.pi / 2.0, sinp) : asin(sinp)

        let sinyCosp = 2.0 * (w * z + x * y)
        let cosyCosp = 1.0 - 2.0 * (y * y + z * z)
        let roll = atan2(sinyCosp, cosyCosp)

        return SIMD3<Float>(pitch, yaw, roll)
    }

    private static func rotationMatrix(pitch: Float, yaw: Float, roll: Float) -> simd_float3x3 {
        let cx = cos(pitch), sx = sin(pitch)
        let cy = cos(yaw), sy = sin(yaw)
        let cz = cos(roll), sz = sin(roll)

        let rx = simd_float3x3(columns: (
            SIMD3<Float>(1, 0, 0),
            SIMD3<Float>(0, cx, sx),
            SIMD3<Float>(0, -sx, cx)
        ))
        let ry = simd_float3x3(columns: (
            SIMD3<Float>(cy, 0, -sy),
            SIMD3<Float>(0, 1, 0),
            SIMD3<Float>(sy, 0, cy)
        ))
        let rz = simd_float3x3(columns: (
            SIMD3<Float>(cz, sz, 0),
            SIMD3<Float>(-sz, cz, 0),
            SIMD3<Float>(0, 0, 1)
        ))
        return rz * ry * rx
    }

    private static func loadAxisConfig(forKey key: String, fallback: AxisSignConfig) -> AxisSignConfig {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode(AxisSignConfig.self, from: data) else {
            return fallback
        }
        return decoded
    }
}
