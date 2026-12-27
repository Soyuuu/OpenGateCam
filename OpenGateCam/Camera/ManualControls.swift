import AVFoundation
import CoreMedia
import Foundation

// MARK: - Slow Shutter Backend (Used automatically when Manual Shutter is slower than 1/FPS)

enum SlowShutterBackend: String, CaseIterable, Identifiable, Sendable {
    case nativeStepPrint
    case temporalBlend

    var id: String { rawValue }

    var label: String {
        switch self {
        case .nativeStepPrint: return "Native Step-Print (Long Physical Exposure)"
        case .temporalBlend: return "Temporal Frame Blend (Smooth Motion Blur)"
        }
    }

    var shortLabel: String {
        switch self {
        case .nativeStepPrint: return "STEP"
        case .temporalBlend: return "BLEND"
        }
    }
}

// MARK: - Shutter Display Unit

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

// MARK: - Manual Control State

struct ManualControlParameters: Equatable, Sendable {
    var isExposureManual: Bool = false
    var iso: Float = 100.0
    /// Unified shutter range: `1/4s` (0.25s) up to `1/8000s` (hardware minExposureDuration).
    var shutterSeconds: Double = 1.0 / 48.0
    var lock180ShutterAngle: Bool = false
    var exposureBiasEV: Float = 0.0

    /// Backend used automatically whenever manual shutter > 1 / baseFPS (e.g. 1/4, 1/6, 1/8, 1/12).
    var slowShutterBackend: SlowShutterBackend = .nativeStepPrint

    var isWBManual: Bool = false
    var wbKelvin: Float = 5000.0
    var wbTint: Float = 0.0

    var isFocusManual: Bool = false
    var focusLensPosition: Float = 0.5

    /// True whenever user manually picked a shutter slower than the current base frame duration.
    func isSlowShutterActive(baseFPS: Double) -> Bool {
        guard isExposureManual, !lock180ShutterAngle, baseFPS > 0 else { return false }
        return shutterSeconds > (1.0 / baseFPS) + 0.002
    }

    /// Computes GPU temporal blend frame count N (2...12) when using Temporal Blend slow shutter.
    func effectiveTemporalBlendFrames(baseFPS: Double) -> Int {
        guard isSlowShutterActive(baseFPS: baseFPS), slowShutterBackend == .temporalBlend else {
            return 1
        }
        let ratio = Int((shutterSeconds * baseFPS).rounded())
        return min(max(ratio, 2), 12)
    }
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

// MARK: - ManualControls Applicator (Separated Fast-Path Setters for Smooth Live Sliders)

enum ManualControls {
    /// Applies all manual controls (used on initial setup / format switch). Caller holds `lockForConfiguration()`.
    static func applyAll(
        _ params: ManualControlParameters,
        baseFPS: Double,
        to device: AVCaptureDevice
    ) -> Double {
        let actualFPS = applyExposureAndFPS(params, baseFPS: baseFPS, to: device)
        applyWhiteBalance(params, to: device)
        applyFocus(params, to: device)
        return actualFPS
    }

    /// Updates ONLY exposure (ISO + Shutter + automatic Slow Shutter when shutter > 1/FPS).
    @discardableResult
    static func applyExposureAndFPS(
        _ params: ManualControlParameters,
        baseFPS: Double,
        to device: AVCaptureDevice
    ) -> Double {
        let format = device.activeFormat
        let isSlow = params.isSlowShutterActive(baseFPS: baseFPS)

        // If slow shutter with Native Step-Print, drop sensor FPS to match requested shutter (down to 1/4s)
        let requestedFPS: Double
        if isSlow && params.slowShutterBackend == .nativeStepPrint {
            let slowFPS = 1.0 / max(params.shutterSeconds, 0.001)
            requestedFPS = max(1.0, min(baseFPS, slowFPS))
        } else {
            requestedFPS = baseFPS
        }

        let (frameDuration, actualFPS) = FormatCatalog.clampedFrameDuration(for: requestedFPS, in: format)
        device.activeVideoMinFrameDuration = frameDuration
        device.activeVideoMaxFrameDuration = frameDuration

        if params.isExposureManual {
            let clampedISO = min(max(params.iso, format.minISO), format.maxISO)
            var desiredShutter = params.shutterSeconds
            if params.lock180ShutterAngle {
                desiredShutter = 1.0 / max(actualFPS * 2.0, 1.0)
            } else if isSlow && params.slowShutterBackend == .temporalBlend {
                // Full frame duration per exposure for smooth temporal trail accumulation
                desiredShutter = 1.0 / max(actualFPS, 1.0)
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
            let clampedBias = min(max(params.exposureBiasEV, device.minExposureTargetBias), device.maxExposureTargetBias)
            device.setExposureTargetBias(clampedBias, completionHandler: nil)
        }

        return actualFPS
    }

    /// Updates ONLY White Balance (Kelvin + Tint with strict per-channel gain clamping).
    static func applyWhiteBalance(
        _ params: ManualControlParameters,
        to device: AVCaptureDevice
    ) {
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
    }

    /// Updates ONLY Focus (auto-disabled on fixed-focus Ultra Wide & Front cameras).
    static func applyFocus(
        _ params: ManualControlParameters,
        to device: AVCaptureDevice
    ) {
        if params.isFocusManual && device.isLockingFocusWithCustomLensPositionSupported {
            let clampedPos = min(max(params.focusLensPosition, 0.0), 1.0)
            device.setFocusModeLocked(lensPosition: clampedPos, completionHandler: nil)
        } else if device.isFocusModeSupported(.continuousAutoFocus) {
            device.focusMode = .continuousAutoFocus
        }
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
