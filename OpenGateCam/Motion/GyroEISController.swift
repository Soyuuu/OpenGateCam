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

    /// Tripod-like still-lock smoothing alpha when camera is held stationary.
    /// All active levels lock micro hand tremors strongly; higher levels provide wider crop headroom.
    var stillSmoothingAlpha: Float {
        switch self {
        case .off: return 1.0
        case .light: return 0.045
        case .medium: return 0.038
        case .strong: return 0.032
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
    let timestamp: Double
    let quaternion: simd_quatf
    let rotationRate: SIMD3<Double>
    let totalAcceleration: SIMD3<Double>
}

// MARK: - GyroEISController (100 Hz CoreMotion + Still-Lock + Zero-Lag Adaptive Pan)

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
    private let bufferCapacity = 1024
    private var ringBuffer: [IMUMotionSample] = []
    private var ringWriteIndex = 0
    private var ringCount = 0

    private var smoothedQuaternion: simd_quatf?
    private var smoothedAngularSpeed: Float = 0.0
    private var currentLevel: GyroEISLevel = .off
    private var isLandscapeLeft: Bool = false

    private var landscapeRightAxis: AxisSignConfig
    private var landscapeLeftAxis: AxisSignConfig
    private var lastHorizonEmitTime: Double = 0

    var onNewMotionSample: ((IMUMotionSample) -> Void)?
    /// Emits `(rollDegrees, pitchDegrees)` at ~20 Hz for Virtual Horizon / Electronic Level UI.
    var onHorizonUpdate: ((Float, Float) -> Void)?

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
        motionManager.deviceMotionUpdateInterval = 0.005 // Request 200 Hz (iOS runs at hardware maximum)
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
        smoothedAngularSpeed = 0.0
        lock.unlock()
    }

    // MARK: - Configuration

    func setLevel(_ level: GyroEISLevel) {
        lock.lock()
        let changed = currentLevel != level
        currentLevel = level
        if changed {
            smoothedQuaternion = nil
            smoothedAngularSpeed = 0.0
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

    // MARK: - Ingestion & Pre-Roll Query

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
        let horizonCallback = onHorizonUpdate
        let leftOrient = isLandscapeLeft
        let shouldEmitHorizon = (horizonCallback != nil) && (motion.timestamp - lastHorizonEmitTime >= 0.05)
        if shouldEmitHorizon { lastHorizonEmitTime = motion.timestamp }
        lock.unlock()

        callback?(sample)

        if shouldEmitHorizon, let hcb = horizonCallback {
            // Compute landscape horizon roll (degrees from level) & pitch (up/down tilt) from smooth gravity vector
            let gx = leftOrient ? g.x : -g.x
            let gy = leftOrient ? -g.y : g.y
            let rollRad = atan2(gy, max(0.001, abs(gx))) * (gx >= 0 ? 1.0 : -1.0)
            let rollDeg = Float(rollRad * 180.0 / .pi)
            let pitchDeg = Float(asin(min(max(-g.z, -1.0), 1.0)) * 180.0 / .pi)
            DispatchQueue.main.async {
                hcb(rollDeg, pitchDeg)
            }
        }
    }

    func samples(from startTime: Double, to endTime: Double) -> [IMUMotionSample] {
        lock.lock()
        let snapshot = ringBuffer
        lock.unlock()

        return snapshot
            .filter { $0.timestamp >= startTime && $0.timestamp <= endTime }
            .sorted { $0.timestamp < $1.timestamp }
    }

    // MARK: - Frame-Synced Still-Lock + Zero-Lag Adaptive Homography

    func homographyForFrame(
        ptsSeconds: Double,
        frameWidth: Int,
        frameHeight: Int,
        horizontalFOVDegrees: Float,
        intrinsicMatrix: simd_float3x3?,
        isFrontCamera: Bool = false
    ) -> (homography: simd_float3x3, uvScale: Float) {
        lock.lock()
        let level = currentLevel
        guard level.isActive, !ringBuffer.isEmpty else {
            lock.unlock()
            return (matrix_identity_float3x3, 1.0)
        }

        let (qRaw, instAngularSpeed) = interpolateSampleLocked(at: ptsSeconds)
        let axisCfg = isLandscapeLeft ? landscapeLeftAxis : landscapeRightAxis

        // Smooth angular velocity over ~4 frames so micro jitter spikes don't break Still-Lock
        smoothedAngularSpeed = smoothedAngularSpeed * 0.72 + instAngularSpeed * 0.28
        let omega = smoothedAngularSpeed

        // Exact pinhole border angular limits for current crop margin & FOV
        let fovRad = max(20.0, min(130.0, horizontalFOVDegrees)) * (.pi / 180.0)
        let tanHalfX = tan(fovRad * 0.5)
        let aspect = Float(max(1, frameWidth)) / Float(max(1, frameHeight))
        let tanHalfY = tanHalfX / max(aspect, 1.0)
        let cropFrac = max(0.0, 1.0 - level.uvScale)

        let maxYawRad = atan((cropFrac * tanHalfX) / (1.0 + level.uvScale * tanHalfX * tanHalfX)) * 0.94
        let maxPitchRad = atan((cropFrac * tanHalfY) / (1.0 + level.uvScale * tanHalfY * tanHalfY)) * 0.94
        let maxRollRad = cropFrac * 0.45

        let qSmooth: simd_quatf
        if let prev = smoothedQuaternion {
            let dotVal = min(1.0, abs(simd_dot(prev.vector, qRaw.vector)))
            let separationRad = 2.0 * acos(dotVal)

            // Stage 1 — Still-Lock Zone: when angular speed < 0.22 rad/s (~12°/s), stay locked at ~0.035 alpha
            // Stage 2 — Intentional Pan / Edge Catch-up: smoothly ramp alpha up to 0.65 so pans have zero delay!
            let panRamp = smoothstep(edge0: 0.22, edge1: 1.15, x: omega)
            let edgeLimit = max(0.012, min(maxYawRad, maxPitchRad) * 0.85)
            let edgeRamp = smoothstep(edge0: edgeLimit * 0.65, edge1: edgeLimit * 1.15, x: separationRad)

            let adaptiveBoost = max(panRamp, edgeRamp)
            let effectiveAlpha = level.stillSmoothingAlpha + adaptiveBoost * (0.65 - level.stillSmoothingAlpha)

            qSmooth = simd_slerp(prev, qRaw, effectiveAlpha)
        } else {
            qSmooth = qRaw
        }
        smoothedQuaternion = qSmooth
        lock.unlock()

        let qComp = simd_normalize(simd_inverse(qSmooth) * qRaw)
        let rawEuler = Self.eulerAngles(from: qComp)

        var pitch = axisCfg.swapPitchYaw ? rawEuler.y : rawEuler.x
        var yaw = axisCfg.swapPitchYaw ? rawEuler.x : rawEuler.y
        var roll = rawEuler.z

        pitch *= axisCfg.pitchSign
        yaw *= axisCfg.yawSign * (isFrontCamera ? -1.0 : 1.0)
        roll *= axisCfg.rollSign * (isFrontCamera ? -1.0 : 1.0)

        // Soft-clamp angles inside exact safe border margin (no black corners)
        yaw = max(-maxYawRad, min(maxYawRad, yaw))
        pitch = max(-maxPitchRad, min(maxPitchRad, pitch))
        roll = max(-maxRollRad, min(maxRollRad, roll))

        let clampedRot = Self.rotationMatrix(pitch: pitch, yaw: yaw, roll: roll)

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
            let fPixels = (w * 0.5) / max(tanHalfX, 0.1)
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

    // MARK: - Helpers

    private func smoothstep(edge0: Float, edge1: Float, x: Float) -> Float {
        let t = max(0.0, min(1.0, (x - edge0) / max(edge1 - edge0, 1e-5)))
        return t * t * (3.0 - 2.0 * t)
    }

    private func interpolateSampleLocked(at timestamp: Double) -> (simd_quatf, Float) {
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
            let speed = Float(simd_length(a.rotationRate))
            if span > 1e-6 {
                let t = Float(max(0.0, min(1.0, (timestamp - b.timestamp) / span)))
                return (simd_slerp(b.quaternion, a.quaternion, t), speed)
            }
            return (b.quaternion, speed)
        }
        let fallback = before ?? after
        let q = fallback?.quaternion ?? simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
        let speed = fallback.map { Float(simd_length($0.rotationRate)) } ?? 0
        return (q, speed)
    }

    private static func eulerAngles(from q: simd_quatf) -> SIMD3<Float> {
        let x = q.imag.x, y = q.imag.y, z = q.imag.z, w = q.real
        let pitch = atan2(2.0 * (w * x + y * z), 1.0 - 2.0 * (x * x + y * y))
        let sinp = 2.0 * (w * y - z * x)
        let yaw = abs(sinp) >= 1.0 ? copysign(.pi / 2.0, sinp) : asin(sinp)
        let roll = atan2(2.0 * (w * z + x * y), 1.0 - 2.0 * (y * y + z * z))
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
