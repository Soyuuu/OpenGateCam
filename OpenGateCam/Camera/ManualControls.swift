import AVFoundation
import CoreMedia
import Foundation

// MARK: - Slow Shutter Mode (2 Modes per SPEC 6.1)

enum SlowShutterMode: String, CaseIterable, Identifiable, Sendable {
    case off
    case nativeStepPrint
    case temporalBlend

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: return "Off"
        case .nativeStepPrint: return "Native Step-Print (Low FPS)"
        case .temporalBlend: return "Temporal Frame Blend (Smooth)"
        }
    }

    var shortLabel: String {
        switch self {
        case .off: return "OFF"
        case .nativeStepPrint: return "STEP"
        case .temporalBlend: return "BLEND"
        }
    }
}

// MARK: - Shutter Display Mode

enum ShutterDisplayUnit: String, CaseIterable, Identifiable, Sendable {
    case angle
    case speed

    var id: String { rawValue }

    var label: String {
        switch self {
        case .angle: return "Angle (180°)"
        case .speed: return "Speed (1/48)"
        }
    }
}

// MARK: - Manual Control State Snapshot

struct ManualControlParameters: Equatable, Sendable {
    var isExposureManual: Bool = false
    var iso: Float = 100.0
    var shutterSeconds: Double = 1.0 / 48.0
    var lock180ShutterAngle: Bool = false
    var exposureBiasEV: Float = 0.0

    var slowShutterMode: SlowShutterMode = .off
    /// Used in `.nativeStepPrint` (e.g., 12, 8, 6, 4, 2 fps -> 1/12s .. 1/2s).
    var stepPrintFPS: Double = 6.0
    /// Used in `.temporalBlend` (N = 2...12 frames blended in GPU).
    var temporalBlendFrames: Int = 4

    var isWBManual: Bool = false
    var wbKelvin: Float = 5000.0
    var wbTint: Float = 0.0

    var isFocusManual: Bool = false
    var focusLensPosition: Float = 0.5
}

// MARK: - Hardware Exposure Bounds (per active format)

struct DeviceControlBounds: Equatable, Sendable {
    let minISO: Float
    let maxISO: Float
    let minExposureSeconds: Double
    let maxExposureSeconds: Double
    let minFrameRate: Double
    let maxFrameRate: Double
    let supportsManualFocus: Bool
    let maxWhiteBalanceGain: Float

    static let fallback = DeviceControlBounds(
        minISO: 32,
        maxISO: 3000,
        minExposureSeconds: 1.0 / 8000.0,
        maxExposureSeconds: 1.0 / 2.0,
        minFrameRate: 2.0,
        maxFrameRate: 30.0,
        supportsManualFocus: true,
        maxWhiteBalanceGain: 4.0
    )

    static func from(device: AVCaptureDevice) -> DeviceControlBounds {
        let format = device.activeFormat
        let ranges = format.videoSupportedFrameRateRanges
        let minFPS = ranges.map(\.minFrameRate).min() ?? 2.0
        let maxFPS = ranges.map(\.maxFrameRate).max() ?? 30.0

        return DeviceControlBounds(
            minISO: format.minISO,
            maxISO: format.maxISO,
            minExposureSeconds: CMTimeGetSeconds(format.minExposureDuration),
            maxExposureSeconds: CMTimeGetSeconds(format.maxExposureDuration),
            minFrameRate: minFPS,
            maxFrameRate: maxFPS,
            supportsManualFocus: device.isLockingFocusWithCustomLensPositionSupported,
            maxWhiteBalanceGain: device.maxWhiteBalanceGain
        )
    }
}

// MARK: - ManualControls Applicator

enum ManualControls {
    /// Applies ISO, Shutter, Slow Shutter (Native Step-Print), White Balance (Kelvin/Tint with strict gain clamp),
    /// and Manual Focus to a locked `AVCaptureDevice`. Caller MUST hold `device.lockForConfiguration()`.
    static func apply(
        _ params: ManualControlParameters,
        baseFPS: Double,
        to device: AVCaptureDevice
    ) -> Double {
        let format = device.activeFormat

        // 1. Frame rate (base FPS vs Native Step-Print slow shutter)
        let requestedFPS: Double
        if params.slowShutterMode == .nativeStepPrint {
            requestedFPS = max(1.0, min(baseFPS, params.stepPrintFPS))
        } else {
            requestedFPS = baseFPS
        }

        let (frameDuration, actualFPS) = FormatCatalog.clampedFrameDuration(for: requestedFPS, in: format)
        device.activeVideoMinFrameDuration = frameDuration
        device.activeVideoMaxFrameDuration = frameDuration

        // 2. Exposure (Auto vs Manual ISO + Shutter)
        if params.isExposureManual {
            let clampedISO = min(max(params.iso, format.minISO), format.maxISO)

            var desiredShutter = params.shutterSeconds
            if params.slowShutterMode == .nativeStepPrint {
                // Full-frame exposure for authentic long-shutter motion blur
                desiredShutter = 1.0 / max(actualFPS, 1.0)
            } else if params.lock180ShutterAngle {
                desiredShutter = 1.0 / max(actualFPS * 2.0, 1.0)
            }

            let maxAllowedByFPS = 1.0 / max(actualFPS, 1.0)
            let minDur = CMTimeGetSeconds(format.minExposureDuration)
            let maxDur = min(CMTimeGetSeconds(format.maxExposureDuration), maxAllowedByFPS)
            let clampedSeconds = min(max(desiredShutter, minDur), max(minDur, maxDur))
            let exposureDuration = CMTime(seconds: clampedSeconds, preferredTimescale: 1_000_000)

            device.setExposureModeCustom(duration: exposureDuration, iso: clampedISO, completionHandler: nil)
        } else {
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            let clampedBias = min(
                max(params.exposureBiasEV, device.minExposureTargetBias),
                device.maxExposureTargetBias
            )
            device.setExposureTargetBias(clampedBias, completionHandler: nil)
        }

        // 3. White Balance (Auto vs Kelvin/Tint with mandatory RGB gain clamping)
        if params.isWBManual, device.isWhiteBalanceModeSupported(.locked) {
            let clampedKelvin = min(max(params.wbKelvin, 2000.0), 10000.0)
            let clampedTint = min(max(params.wbTint, -150.0), 150.0)
            let tempAndTint = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(
                temperature: clampedKelvin,
                tint: clampedTint
            )
            let rawGains = device.deviceWhiteBalanceGains(for: tempAndTint)
            let maxGain = max(1.0, device.maxWhiteBalanceGain - 0.001)
            let safeGains = AVCaptureDevice.WhiteBalanceGains(
                redGain: min(max(rawGains.redGain, 1.0), maxGain),
                greenGain: min(max(rawGains.greenGain, 1.0), maxGain),
                blueGain: min(max(rawGains.blueGain, 1.0), maxGain)
            )
            device.setWhiteBalanceModeLocked(with: safeGains, completionHandler: nil)
        } else if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
            device.whiteBalanceMode = .continuousAutoWhiteBalance
        }

        // 4. Manual Focus (Auto-disabled on 0.5x Ultra Wide fixed focus)
        if params.isFocusManual && device.isLockingFocusWithCustomLensPositionSupported {
            let clampedPos = min(max(params.focusLensPosition, 0.0), 1.0)
            device.setFocusModeLocked(lensPosition: clampedPos, completionHandler: nil)
        } else if device.isFocusModeSupported(.continuousAutoFocus) {
            device.focusMode = .continuousAutoFocus
        }

        return actualFPS
    }

    static func kelvinAndTint(from device: AVCaptureDevice) -> (kelvin: Float, tint: Float) {
        let gains = device.deviceWhiteBalanceGains
        let maxGain = max(1.0, device.maxWhiteBalanceGain)
        guard gains.redGain >= 1.0, gains.redGain <= maxGain,
              gains.greenGain >= 1.0, gains.greenGain <= maxGain,
              gains.blueGain >= 1.0, gains.blueGain <= maxGain else {
            return (5000.0, 0.0)
        }
        let values = device.temperatureAndTintValues(for: gains)
        return (
            kelvin: min(max(values.temperature, 2000.0), 10000.0),
            tint: min(max(values.tint, -150.0), 150.0)
        )
    }
}
