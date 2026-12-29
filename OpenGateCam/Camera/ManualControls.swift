import AVFoundation
import CoreMedia
import Foundation

// MARK: - Focus Area Mode (Camera-Style: Full Auto Wide / Center / Tap-Spot / Manual)

enum FocusAreaMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case wideAuto
    case center
    case tapSpot
    case manual

    var id: String { rawValue }

    var label: String {
        switch self {
        case .wideAuto: return "Full Auto (Wide)"
        case .center: return "Center (Tengah)"
        case .tapSpot: return "Tap / Spot"
        case .manual: return "Manual (MF)"
        }
    }

    var shortLabel: String {
        switch self {
        case .wideAuto: return "AUTO"
        case .center: return "CENTER"
        case .tapSpot: return "TAP"
        case .manual: return "MF"
        }
    }

    var railBadge: String {
        switch self {
        case .wideAuto: return "A"
        case .center: return "C"
        case .tapSpot: return "T"
        case .manual: return "M"
        }
    }
}

// MARK: - Focus Range Restriction (Hardware `autoFocusRangeRestriction`)

enum FocusRangeOption: String, CaseIterable, Identifiable, Codable, Sendable {
    case all
    case near
    case far

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return "Semua Jangkauan (All)"
        case .near: return "Dekat (Near)"
        case .far: return "Jauh (Far)"
        }
    }

    var shortLabel: String {
        switch self {
        case .all: return "ALL"
        case .near: return "NEAR"
        case .far: return "FAR"
        }
    }

    var avRestriction: AVCaptureDevice.AutoFocusRangeRestriction {
        switch self {
        case .all: return .none
        case .near: return .near
        case .far: return .far
        }
    }
}

// MARK: - Slow Shutter Backend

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
    /// `true` = Manual ISO, `false` = Auto ISO (still runs smoothly when Shutter is locked = Shutter Priority!).
    var isExposureManual: Bool = false
    /// `true` = Manual Shutter Speed locked (independent of Auto/Manual ISO).
    var isShutterManual: Bool = false
    var iso: Float = 100.0
    var shutterSeconds: Double = 1.0 / 48.0
    var lock180ShutterAngle: Bool = false
    var exposureBiasEV: Float = 0.0
    var slowShutterBackend: SlowShutterBackend = .nativeStepPrint

    var isWBManual: Bool = false
    var wbKelvin: Float = 5000.0
    var wbTint: Float = 0.0

    var isFocusManual: Bool = false
    var focusLensPosition: Float = 0.5
    var focusAreaMode: FocusAreaMode = .wideAuto
    var focusRange: FocusRangeOption = .all
    var smoothAutoFocus: Bool = true

    var isShutterLocked: Bool {
        isShutterManual || lock180ShutterAngle
    }

    /// True when Shutter is locked (e.g. 180° or 1/50) while ISO remains automatic (`Tv` Shutter Priority).
    var isShutterPriorityAutoISO: Bool {
        isShutterLocked && !isExposureManual
    }

    func isSlowShutterActive(baseFPS: Double) -> Bool {
        guard (isShutterManual || isExposureManual), !lock180ShutterAngle, baseFPS > 0 else { return false }
        return shutterSeconds > (1.0 / baseFPS) + 0.002
    }

    func effectiveTemporalBlendFrames(baseFPS: Double) -> Int {
        guard isSlowShutterActive(baseFPS: baseFPS), slowShutterBackend == .temporalBlend else {
            return 1
        }
        let ratio = Int((shutterSeconds * baseFPS).rounded())
        return min(max(ratio, 2), 12)
    }
}

// MARK: - Hardware Exposure Bounds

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

    @discardableResult
    static func applyExposureAndFPS(
        _ params: ManualControlParameters,
        baseFPS: Double,
        to device: AVCaptureDevice
    ) -> Double {
        let format = device.activeFormat
        let isSlow = params.isSlowShutterActive(baseFPS: baseFPS)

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

        if params.isExposureManual || params.isShutterLocked {
            let desiredISO: Float = params.isExposureManual ? params.iso : device.iso
            let clampedISO = min(max(desiredISO, format.minISO), format.maxISO)
            var desiredShutter: Double
            if params.lock180ShutterAngle {
                desiredShutter = 1.0 / max(actualFPS * 2.0, 1.0)
            } else if params.isShutterManual || params.isExposureManual {
                desiredShutter = params.shutterSeconds
                if isSlow && params.slowShutterBackend == .temporalBlend {
                    desiredShutter = 1.0 / max(actualFPS, 1.0)
                }
            } else {
                desiredShutter = CMTimeGetSeconds(device.exposureDuration)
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

    static func applyFocus(
        _ params: ManualControlParameters,
        to device: AVCaptureDevice
    ) {
        if device.isAutoFocusRangeRestrictionSupported {
            device.autoFocusRangeRestriction = params.focusRange.avRestriction
        }
        if device.isSmoothAutoFocusSupported {
            device.isSmoothAutoFocusEnabled = params.smoothAutoFocus
        }

        if (params.isFocusManual || params.focusAreaMode == .manual) && device.isLockingFocusWithCustomLensPositionSupported {
            let clampedPos = min(max(params.focusLensPosition, 0.0), 1.0)
            device.setFocusModeLocked(lensPosition: clampedPos, completionHandler: nil)
            return
        }

        // Center & Full Auto Wide both use smooth continuous auto-focus anchored at center
        if params.focusAreaMode == .center || params.focusAreaMode == .wideAuto {
            if device.isFocusPointOfInterestSupported {
                device.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5)
            }
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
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
