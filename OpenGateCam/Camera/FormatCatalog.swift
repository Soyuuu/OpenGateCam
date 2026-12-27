import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

// MARK: - Physical Lens Definition (iPhone 11 Pro)

enum CameraLens: String, CaseIterable, Identifiable, Sendable {
    case ultraWide
    case wide
    case telephoto

    var id: String { rawValue }

    var label: String {
        switch self {
        case .ultraWide: return "0.5x"
        case .wide: return "1x"
        case .telephoto: return "2x"
        }
    }

    var fullName: String {
        switch self {
        case .ultraWide: return "Ultra Wide (f/2.4)"
        case .wide: return "Wide (f/1.8 OIS)"
        case .telephoto: return "Telephoto (f/2.0 OIS)"
        }
    }

    var deviceType: AVCaptureDevice.DeviceType {
        switch self {
        case .ultraWide: return .builtInUltraWideCamera
        case .wide: return .builtInWideAngleCamera
        case .telephoto: return .builtInTelephotoCamera
        }
    }

    var supportsManualFocus: Bool {
        self != .ultraWide
    }

    var hasOIS: Bool {
        self != .ultraWide
    }

    func physicalDevice() -> AVCaptureDevice? {
        AVCaptureDevice.default(deviceType, for: .video, position: .back)
    }
}

// MARK: - Open Gate & Unlocked Capture Modes

enum CaptureMode: String, CaseIterable, Identifiable, Sendable {
    case openGate4K
    case openGate3K
    case openGate2K
    case allUnlocked

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .openGate4K: return "4K OG"
        case .openGate3K: return "3K OG"
        case .openGate2K: return "2K OG"
        case .allUnlocked: return "UNLOCKED"
        }
    }

    var displayTitle: String {
        switch self {
        case .openGate4K: return "4K Open Gate (4:3)"
        case .openGate3K: return "3K Open Gate (4:3)"
        case .openGate2K: return "2K Open Gate (4:3)"
        case .allUnlocked: return "All Unlocked Formats"
        }
    }

    var isOpenGatePreset: Bool {
        self != .allUnlocked
    }

    /// Output dimensions for AVAssetWriter. For `.allUnlocked`, falls back to native format dimensions.
    func outputDimensions(
        nativeDimensions: CMVideoDimensions,
        useAlternateSize: Bool
    ) -> CMVideoDimensions {
        switch self {
        case .openGate4K:
            return useAlternateSize
                ? CMVideoDimensions(width: 3840, height: 2880)
                : CMVideoDimensions(width: 4032, height: 3024)
        case .openGate3K:
            return useAlternateSize
                ? CMVideoDimensions(width: 2880, height: 2160)
                : CMVideoDimensions(width: 3072, height: 2304)
        case .openGate2K:
            return useAlternateSize
                ? CMVideoDimensions(width: 1920, height: 1440)
                : CMVideoDimensions(width: 2048, height: 1536)
        case .allUnlocked:
            return nativeDimensions
        }
    }

    var defaultBitrateMbps: Double {
        switch self {
        case .openGate4K: return 80.0
        case .openGate3K: return 55.0
        case .openGate2K: return 35.0
        case .allUnlocked: return 60.0
        }
    }
}

// MARK: - Format Descriptor

struct CameraFormatOption: Identifiable, Hashable, Sendable {
    /// Index into `device.formats` for deterministic O(1) lookup.
    let id: Int
    let width: Int32
    let height: Int32
    let minFPS: Double
    let maxFPS: Double
    let isOpenGate4by3: Bool
    let isBinned: Bool
    let supportsP3D65: Bool
    let supportsNativeStabilization: Bool
    let mediaSubType: FourCharCode
    let fieldOfView: Float

    var pixelCount: Int64 {
        Int64(width) * Int64(height)
    }

    var dimensions: CMVideoDimensions {
        CMVideoDimensions(width: width, height: height)
    }

    var aspectRatio: Double {
        guard height > 0 else { return 0 }
        return Double(width) / Double(height)
    }

    var aspectLabel: String {
        if isOpenGate4by3 {
            return "4:3"
        }
        if abs(aspectRatio - (16.0 / 9.0)) < 0.02 {
            return "16:9"
        }
        if abs(aspectRatio - 1.0) < 0.02 {
            return "1:1"
        }
        return String(format: "%.2f:1", aspectRatio)
    }

    var resolutionLabel: String {
        "\(width)×\(height)"
    }

    var pixelFormatName: String {
        FormatCatalog.fourCharCodeString(mediaSubType)
    }

    var maxFPSLabel: String {
        if abs(maxFPS.rounded() - maxFPS) < 0.05 {
            return "\(Int(maxFPS.rounded())) fps"
        }
        return String(format: "%.2f fps", maxFPS)
    }

    var summaryLabel: String {
        let binTag = isBinned ? "Bin" : "Full"
        let gamutTag = supportsP3D65 ? "P3" : "sRGB"
        return "\(resolutionLabel) (\(aspectLabel)) • ≤\(maxFPSLabel) • \(binTag) • \(gamutTag)"
    }
}

// MARK: - Dynamic Format Catalog

enum FormatCatalog {
    private static let fourByThreeTarget = 4.0 / 3.0
    private static let fourByThreeTolerance = 0.01

    static func isFourByThree(width: Int32, height: Int32) -> Bool {
        guard width > 0, height > 0 else { return false }
        let ratio = Double(width) / Double(height)
        return abs(ratio - fourByThreeTarget) < fourByThreeTolerance
    }

    static func isSupportedVideoSubType(_ subType: FourCharCode) -> Bool {
        subType == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
        subType == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    }

    static func fourCharCodeString(_ code: FourCharCode) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF)
        ]
        return String(bytes: bytes, encoding: .ascii) ?? "????"
    }

    /// Enumerates all usable video formats exposed by `device.formats`.
    static func allFormats(for device: AVCaptureDevice) -> [CameraFormatOption] {
        var result: [CameraFormatOption] = []
        result.reserveCapacity(device.formats.count)

        for (index, format) in device.formats.enumerated() {
            let desc = format.formatDescription
            guard CMFormatDescriptionGetMediaType(desc) == kCMMediaType_Video else { continue }

            let subType = CMFormatDescriptionGetMediaSubType(desc)
            guard isSupportedVideoSubType(subType) else { continue }

            let dims = CMVideoFormatDescriptionGetDimensions(desc)
            guard dims.width > 0, dims.height > 0 else { continue }

            let ranges = format.videoSupportedFrameRateRanges
            guard !ranges.isEmpty else { continue }

            let minFPS = ranges.map(\.minFrameRate).min() ?? 1.0
            let maxFPS = ranges.map(\.maxFrameRate).max() ?? 30.0
            let isOG = isFourByThree(width: dims.width, height: dims.height)
            let supportsP3 = format.supportedColorSpaces.contains(.P3_D65)
            let supportsStab = format.isVideoStabilizationModeSupported(.standard)

            result.append(
                CameraFormatOption(
                    id: index,
                    width: dims.width,
                    height: dims.height,
                    minFPS: minFPS,
                    maxFPS: maxFPS,
                    isOpenGate4by3: isOG,
                    isBinned: format.isVideoBinned,
                    supportsP3D65: supportsP3,
                    supportsNativeStabilization: supportsStab,
                    mediaSubType: subType,
                    fieldOfView: format.videoFieldOfView
                )
            )
        }

        return result
    }

    /// Deduplicates identical `(width, height, maxFPS, isBinned)` entries for clean UI selection,
    /// keeping the best underlying format (preferring P3 D65 and 420v).
    static func unlockedFormats(for device: AVCaptureDevice) -> [CameraFormatOption] {
        struct Key: Hashable {
            let width: Int32
            let height: Int32
            let maxFPSRounded: Int
            let isBinned: Bool
        }

        var bestByKey: [Key: CameraFormatOption] = [:]
        for option in allFormats(for: device) {
            let key = Key(
                width: option.width,
                height: option.height,
                maxFPSRounded: Int(option.maxFPS.rounded()),
                isBinned: option.isBinned
            )
            if let existing = bestByKey[key] {
                if qualityScore(option) > qualityScore(existing) {
                    bestByKey[key] = option
                }
            } else {
                bestByKey[key] = option
            }
        }

        return bestByKey.values.sorted { lhs, rhs in
            if lhs.isOpenGate4by3 != rhs.isOpenGate4by3 {
                return lhs.isOpenGate4by3 && !rhs.isOpenGate4by3
            }
            if lhs.pixelCount != rhs.pixelCount {
                return lhs.pixelCount > rhs.pixelCount
            }
            if lhs.maxFPS != rhs.maxFPS {
                return lhs.maxFPS > rhs.maxFPS
            }
            if lhs.isBinned != rhs.isBinned {
                return !lhs.isBinned && rhs.isBinned
            }
            return lhs.id < rhs.id
        }
    }

    /// Selects the highest-resolution unbinned 4:3 Open Gate format (4032x3024 on iPhone 11 Pro).
    static func bestOpenGateFormat(
        for device: AVCaptureDevice,
        preferredFPS: Double = 30.0
    ) -> (format: AVCaptureDevice.Format, option: CameraFormatOption)? {
        let candidates = allFormats(for: device).filter(\.isOpenGate4by3)
        guard !candidates.isEmpty else { return nil }

        let sorted = candidates.sorted { lhs, rhs in
            // 1. Largest sensor readout (4032x3024)
            if lhs.pixelCount != rhs.pixelCount {
                return lhs.pixelCount > rhs.pixelCount
            }
            // 2. Unbinned preferred over binned
            if lhs.isBinned != rhs.isBinned {
                return !lhs.isBinned && rhs.isBinned
            }
            // 3. Supports requested FPS
            let lhsSupportsFPS = lhs.maxFPS + 0.05 >= preferredFPS
            let rhsSupportsFPS = rhs.maxFPS + 0.05 >= preferredFPS
            if lhsSupportsFPS != rhsSupportsFPS {
                return lhsSupportsFPS && !rhsSupportsFPS
            }
            // 4. Higher max FPS
            if abs(lhs.maxFPS - rhs.maxFPS) > 0.1 {
                return lhs.maxFPS > rhs.maxFPS
            }
            // 5. Display P3 D65 & 420v preference
            return qualityScore(lhs) > qualityScore(rhs)
        }

        guard let best = sorted.first, best.id < device.formats.count else { return nil }
        return (device.formats[best.id], best)
    }

    /// Returns standard cinema/video FPS presets supported by the given format.
    static func supportedFPSPresets(for format: AVCaptureDevice.Format) -> [Double] {
        let standards: [Double] = [24.0, 25.0, 30.0, 48.0, 50.0, 60.0, 120.0, 240.0]
        let ranges = format.videoSupportedFrameRateRanges
        var available: [Double] = []

        for fps in standards {
            let supported = ranges.contains { range in
                fps >= range.minFrameRate - 0.05 && fps <= range.maxFrameRate + 0.05
            }
            if supported {
                available.append(fps)
            }
        }

        if available.isEmpty, let maxRate = ranges.map(\.maxFrameRate).max() {
            available.append(floor(maxRate))
        }
        return available
    }

    /// Clamps `targetFPS` safely within `format.videoSupportedFrameRateRanges` so setting
    /// `activeVideoMinFrameDuration` / `activeVideoMaxFrameDuration` never throws an exception.
    static func clampedFrameDuration(
        for targetFPS: Double,
        in format: AVCaptureDevice.Format
    ) -> (duration: CMTime, actualFPS: Double) {
        let ranges = format.videoSupportedFrameRateRanges
        guard !ranges.isEmpty else {
            return (CMTime(value: 1, timescale: 30), 30.0)
        }

        // Find a range that contains targetFPS, or the closest range.
        let matchingRange = ranges.first { range in
            targetFPS >= range.minFrameRate - 0.05 && targetFPS <= range.maxFrameRate + 0.05
        } ?? ranges.min { lhs, rhs in
            let lDist = min(abs(lhs.minFrameRate - targetFPS), abs(lhs.maxFrameRate - targetFPS))
            let rDist = min(abs(rhs.minFrameRate - targetFPS), abs(rhs.maxFrameRate - targetFPS))
            return lDist < rDist
        }!

        let clampedFPS = min(max(targetFPS, matchingRange.minFrameRate), matchingRange.maxFrameRate)

        // Exact rational CMTime when targeting integer FPS, clamped inside [minFrameDuration, maxFrameDuration].
        let candidateDuration: CMTime
        if abs(clampedFPS.rounded() - clampedFPS) < 0.01 {
            candidateDuration = CMTime(value: 1, timescale: CMTimeScale(clampedFPS.rounded()))
        } else {
            candidateDuration = CMTime(seconds: 1.0 / clampedFPS, preferredTimescale: 600)
        }

        let boundedDuration: CMTime
        if CMTimeCompare(candidateDuration, matchingRange.minFrameDuration) < 0 {
            boundedDuration = matchingRange.minFrameDuration
        } else if CMTimeCompare(candidateDuration, matchingRange.maxFrameDuration) > 0 {
            boundedDuration = matchingRange.maxFrameDuration
        } else {
            boundedDuration = candidateDuration
        }

        let seconds = CMTimeGetSeconds(boundedDuration)
        let actualFPS = seconds > 0 ? (1.0 / seconds) : clampedFPS
        return (boundedDuration, actualFPS)
    }

    private static func qualityScore(_ option: CameraFormatOption) -> Int {
        var score = 0
        if option.supportsP3D65 { score += 4 }
        if !option.isBinned { score += 2 }
        if option.mediaSubType == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange { score += 1 }
        return score
    }
}
