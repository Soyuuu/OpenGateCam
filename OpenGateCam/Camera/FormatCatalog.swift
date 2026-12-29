import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

// MARK: - Physical Lens Definition (iPhone 11 Pro: 0.5x / 1x / 2x + Front Camera)

enum CameraLens: String, CaseIterable, Identifiable, Sendable {
    case ultraWide
    case wide
    case telephoto
    case front

    var id: String { rawValue }

    var label: String {
        switch self {
        case .ultraWide: return "0.5x"
        case .wide: return "1x"
        case .telephoto: return "2x"
        case .front: return "Front"
        }
    }

    var nativeFocalLengthMM: Double {
        switch self {
        case .ultraWide: return 13.0
        case .wide: return 26.0
        case .telephoto: return 52.0
        case .front: return 23.0
        }
    }

    var focalLengthLabel: String {
        switch self {
        case .ultraWide: return "13mm"
        case .wide: return "26mm"
        case .telephoto: return "52mm"
        case .front: return "23mm"
        }
    }

    var apertureLabel: String {
        switch self {
        case .ultraWide: return "f/2.4"
        case .wide: return "f/1.8"
        case .telephoto: return "f/2.0"
        case .front: return "f/2.2"
        }
    }

    var fullName: String {
        switch self {
        case .ultraWide: return "13mm Ultra Wide (f/2.4)"
        case .wide: return "26mm Wide (f/1.8 OIS)"
        case .telephoto: return "52mm Telephoto (f/2.0 OIS)"
        case .front: return "23mm Front TrueDepth (f/2.2)"
        }
    }

    var deviceType: AVCaptureDevice.DeviceType {
        switch self {
        case .ultraWide: return .builtInUltraWideCamera
        case .wide: return .builtInWideAngleCamera
        case .telephoto: return .builtInTelephotoCamera
        case .front: return .builtInWideAngleCamera
        }
    }

    var position: AVCaptureDevice.Position {
        self == .front ? .front : .back
    }

    var isFront: Bool {
        self == .front
    }

    var supportsManualFocus: Bool {
        self == .wide || self == .telephoto
    }

    var hasOIS: Bool {
        self == .wide || self == .telephoto
    }

    func physicalDevice() -> AVCaptureDevice? {
        AVCaptureDevice.default(deviceType, for: .video, position: position)
    }
}

// MARK: - Focal Length Presets (mm Digital/Optical Zoom)

enum FocalLengthPreset: Int, CaseIterable, Identifiable, Sendable {
    case mm13 = 13
    case mm26 = 26
    case mm35 = 35
    case mm50 = 50
    case mm85 = 85

    var id: Int { rawValue }

    var label: String { "\(rawValue)mm" }

    var focalMM: Double { Double(rawValue) }

    /// Preferred physical back lens for maximum optical sharpness when not recording.
    var optimalBackLens: CameraLens {
        switch self {
        case .mm13: return .ultraWide
        case .mm26, .mm35: return .wide
        case .mm50, .mm85: return .telephoto
        }
    }
}

// MARK: - Open Gate (4:3), Standard 16:9 & All Unlocked Modes

enum CaptureMode: String, CaseIterable, Identifiable, Sendable {
    case openGate4K
    case openGate3K
    case openGate2K
    case uhd16x9
    case fhd16x9
    case allUnlocked

    var id: String { rawValue }

    var badgeTop: String {
        switch self {
        case .openGate4K: return "OG 4K"
        case .openGate3K: return "OG 3K"
        case .openGate2K: return "OG 2K"
        case .uhd16x9: return "4K"
        case .fhd16x9: return "1080p"
        case .allUnlocked: return "RAW+"
        }
    }

    var badgeBottom: String {
        switch self {
        case .openGate4K, .openGate3K, .openGate2K: return "4:3"
        case .uhd16x9, .fhd16x9: return "16:9"
        case .allUnlocked: return "ALL"
        }
    }

    var shortLabel: String {
        switch self {
        case .openGate4K: return "4K OG"
        case .openGate3K: return "3K OG"
        case .openGate2K: return "2K OG"
        case .uhd16x9: return "4K 16:9"
        case .fhd16x9: return "1080p 16:9"
        case .allUnlocked: return "Unlocked"
        }
    }

    var displayTitle: String {
        switch self {
        case .openGate4K: return "4K Open Gate (4:3)"
        case .openGate3K: return "3K Open Gate (4:3)"
        case .openGate2K: return "2K Open Gate (4:3)"
        case .uhd16x9: return "4K UHD (16:9)"
        case .fhd16x9: return "1080p Full HD (16:9)"
        case .allUnlocked: return "All Unlocked Formats"
        }
    }

    var isOpenGatePreset: Bool {
        switch self {
        case .openGate4K, .openGate3K, .openGate2K: return true
        default: return false
        }
    }

    var isSixteenByNinePreset: Bool {
        self == .uhd16x9 || self == .fhd16x9
    }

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
        case .uhd16x9:
            return CMVideoDimensions(width: 3840, height: 2160)
        case .fhd16x9:
            return CMVideoDimensions(width: 1920, height: 1080)
        case .allUnlocked:
            return nativeDimensions
        }
    }

    var defaultBitrateMbps: Double {
        switch self {
        case .openGate4K: return 80.0
        case .openGate3K: return 55.0
        case .openGate2K: return 35.0
        case .uhd16x9: return 65.0
        case .fhd16x9: return 30.0
        case .allUnlocked: return 60.0
        }
    }
}

// MARK: - Native ISP Stabilization Fallback (16:9 Only)

enum NativeISPStabilizationMode: String, CaseIterable, Identifiable, Sendable {
    case off
    case standard
    case cinematic
    case cinematicExtended

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: return "Off"
        case .standard: return "Standard"
        case .cinematic: return "Cinematic"
        case .cinematicExtended: return "Cinematic Extended"
        }
    }

    var avMode: AVCaptureVideoStabilizationMode {
        switch self {
        case .off: return .off
        case .standard: return .standard
        case .cinematic: return .cinematic
        case .cinematicExtended: return .cinematicExtended
        }
    }
}

// MARK: - Format Descriptor

struct CameraFormatOption: Identifiable, Hashable, Sendable {
    let id: Int
    let width: Int32
    let height: Int32
    let minFPS: Double
    let maxFPS: Double
    let isOpenGate4by3: Bool
    let isSixteenByNine: Bool
    let isBinned: Bool
    let supportsP3D65: Bool
    let supportedNativeStabilizations: [NativeISPStabilizationMode]
    let mediaSubType: FourCharCode
    let fieldOfView: Float

    var pixelCount: Int64 { Int64(width) * Int64(height) }
    var dimensions: CMVideoDimensions { CMVideoDimensions(width: width, height: height) }
    var aspectRatio: Double { height > 0 ? Double(width) / Double(height) : 0 }

    var aspectLabel: String {
        if isOpenGate4by3 { return "4:3" }
        if isSixteenByNine { return "16:9" }
        if abs(aspectRatio - 1.0) < 0.02 { return "1:1" }
        return String(format: "%.2f:1", aspectRatio)
    }

    var resolutionLabel: String { "\(width)×\(height)" }
    var pixelFormatName: String { FormatCatalog.fourCharCodeString(mediaSubType) }

    var maxFPSLabel: String {
        abs(maxFPS.rounded() - maxFPS) < 0.05
            ? "\(Int(maxFPS.rounded())) fps"
            : String(format: "%.2f fps", maxFPS)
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
    private static let sixteenByNineTarget = 16.0 / 9.0

    static func isFourByThree(width: Int32, height: Int32) -> Bool {
        guard width > 0, height > 0 else { return false }
        return abs((Double(width) / Double(height)) - fourByThreeTarget) < 0.01
    }

    static func isSixteenByNine(width: Int32, height: Int32) -> Bool {
        guard width > 0, height > 0 else { return false }
        return abs((Double(width) / Double(height)) - sixteenByNineTarget) < 0.02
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
            let is16x9 = isSixteenByNine(width: dims.width, height: dims.height)
            let supportsP3 = format.supportedColorSpaces.contains(.P3_D65)

            var stabModes: [NativeISPStabilizationMode] = [.off]
            if !isOG {
                for mode in [NativeISPStabilizationMode.standard, .cinematic, .cinematicExtended] {
                    if format.isVideoStabilizationModeSupported(mode.avMode) {
                        stabModes.append(mode)
                    }
                }
            }

            result.append(
                CameraFormatOption(
                    id: index,
                    width: dims.width,
                    height: dims.height,
                    minFPS: minFPS,
                    maxFPS: maxFPS,
                    isOpenGate4by3: isOG,
                    isSixteenByNine: is16x9,
                    isBinned: format.isVideoBinned,
                    supportsP3D65: supportsP3,
                    supportedNativeStabilizations: stabModes,
                    mediaSubType: subType,
                    fieldOfView: format.videoFieldOfView
                )
            )
        }
        return result
    }

    static func unlockedFormats(for device: AVCaptureDevice) -> [CameraFormatOption] {
        struct Key: Hashable {
            let width: Int32
            let height: Int32
            let maxFPSRounded: Int
            let isBinned: Bool
        }
        var bestByKey: [Key: CameraFormatOption] = [:]
        for option in allFormats(for: device) {
            let key = Key(width: option.width, height: option.height, maxFPSRounded: Int(option.maxFPS.rounded()), isBinned: option.isBinned)
            if let existing = bestByKey[key] {
                if qualityScore(option) > qualityScore(existing) { bestByKey[key] = option }
            } else {
                bestByKey[key] = option
            }
        }
        return bestByKey.values.sorted { lhs, rhs in
            if lhs.isOpenGate4by3 != rhs.isOpenGate4by3 { return lhs.isOpenGate4by3 && !rhs.isOpenGate4by3 }
            if lhs.pixelCount != rhs.pixelCount { return lhs.pixelCount > rhs.pixelCount }
            if lhs.maxFPS != rhs.maxFPS { return lhs.maxFPS > rhs.maxFPS }
            if lhs.isBinned != rhs.isBinned { return !lhs.isBinned && rhs.isBinned }
            return lhs.id < rhs.id
        }
    }

    static func bestOpenGateFormat(
        for device: AVCaptureDevice,
        preferredFPS: Double = 30.0
    ) -> (format: AVCaptureDevice.Format, option: CameraFormatOption)? {
        let candidates = allFormats(for: device).filter(\.isOpenGate4by3)
        guard !candidates.isEmpty else { return nil }

        let sorted = candidates.sorted { lhs, rhs in
            if lhs.pixelCount != rhs.pixelCount { return lhs.pixelCount > rhs.pixelCount }
            if lhs.isBinned != rhs.isBinned { return !lhs.isBinned && rhs.isBinned }
            let lhsSupportsFPS = lhs.maxFPS + 0.05 >= preferredFPS
            let rhsSupportsFPS = rhs.maxFPS + 0.05 >= preferredFPS
            if lhsSupportsFPS != rhsSupportsFPS { return lhsSupportsFPS && !rhsSupportsFPS }
            if abs(lhs.maxFPS - rhs.maxFPS) > 0.1 { return lhs.maxFPS > rhs.maxFPS }
            return qualityScore(lhs) > qualityScore(rhs)
        }
        guard let best = sorted.first, best.id < device.formats.count else { return nil }
        return (device.formats[best.id], best)
    }

    static func best16x9Format(
        for device: AVCaptureDevice,
        targetWidth: Int32,
        preferredFPS: Double
    ) -> (format: AVCaptureDevice.Format, option: CameraFormatOption)? {
        let candidates = allFormats(for: device).filter(\.isSixteenByNine)
        guard !candidates.isEmpty else { return nil }
        let exactWidth = candidates.filter { $0.width == targetWidth }
        let pool = exactWidth.isEmpty ? candidates : exactWidth

        let sorted = pool.sorted { lhs, rhs in
            let lhsSupportsFPS = lhs.maxFPS + 0.05 >= preferredFPS
            let rhsSupportsFPS = rhs.maxFPS + 0.05 >= preferredFPS
            if lhsSupportsFPS != rhsSupportsFPS { return lhsSupportsFPS && !rhsSupportsFPS }
            if abs(lhs.maxFPS - rhs.maxFPS) > 0.1 {
                if preferredFPS <= 60.05 {
                    let lhsHigh = lhs.maxFPS <= 60.5
                    let rhsHigh = rhs.maxFPS <= 60.5
                    if lhsHigh != rhsHigh { return lhsHigh && !rhsHigh }
                }
                return lhs.maxFPS > rhs.maxFPS
            }
            if lhs.isBinned != rhs.isBinned { return !lhs.isBinned && rhs.isBinned }
            return qualityScore(lhs) > qualityScore(rhs)
        }
        guard let best = sorted.first, best.id < device.formats.count else { return nil }
        return (device.formats[best.id], best)
    }

    static func supportedFPSPresets(for format: AVCaptureDevice.Format) -> [Double] {
        let standards: [Double] = [24.0, 25.0, 30.0, 48.0, 50.0, 60.0, 120.0, 240.0]
        let ranges = format.videoSupportedFrameRateRanges
        var available: [Double] = []
        for fps in standards {
            if ranges.contains(where: { fps >= $0.minFrameRate - 0.05 && fps <= $0.maxFrameRate + 0.05 }) {
                available.append(fps)
            }
        }
        if available.isEmpty, let maxRate = ranges.map(\.maxFrameRate).max() {
            available.append(floor(maxRate))
        }
        return available
    }

    /// Returns all FPS presets reachable in the selected capture mode (e.g. unlocks 60/120/240fps in 16:9 1080p).
    static func supportedFPSPresets(
        for device: AVCaptureDevice,
        mode: CaptureMode,
        activeFormat: AVCaptureDevice.Format
    ) -> [Double] {
        guard mode.isSixteenByNinePreset else {
            return supportedFPSPresets(for: activeFormat)
        }
        let targetWidth: Int32 = (mode == .uhd16x9) ? 3840 : 1920
        let all16x9 = allFormats(for: device).filter { $0.isSixteenByNine && $0.width == targetWidth }
        let standards: [Double] = [24.0, 25.0, 30.0, 48.0, 50.0, 60.0, 120.0, 240.0]
        var union = Set<Double>()
        for opt in all16x9 where opt.id < device.formats.count {
            let ranges = device.formats[opt.id].videoSupportedFrameRateRanges
            for fps in standards {
                if ranges.contains(where: { fps >= $0.minFrameRate - 0.05 && fps <= $0.maxFrameRate + 0.05 }) {
                    union.insert(fps)
                }
            }
        }
        let sorted = union.sorted()
        return sorted.isEmpty ? supportedFPSPresets(for: activeFormat) : sorted
    }

    static func clampedFrameDuration(
        for targetFPS: Double,
        in format: AVCaptureDevice.Format
    ) -> (duration: CMTime, actualFPS: Double) {
        let ranges = format.videoSupportedFrameRateRanges
        guard !ranges.isEmpty else {
            return (CMTime(value: 1, timescale: 30), 30.0)
        }
        let matchingRange = ranges.first { range in
            targetFPS >= range.minFrameRate - 0.05 && targetFPS <= range.maxFrameRate + 0.05
        } ?? ranges.min { lhs, rhs in
            let lDist = min(abs(lhs.minFrameRate - targetFPS), abs(lhs.maxFrameRate - targetFPS))
            let rDist = min(abs(rhs.minFrameRate - targetFPS), abs(rhs.maxFrameRate - targetFPS))
            return lDist < rDist
        }!

        let clampedFPS = min(max(targetFPS, matchingRange.minFrameRate), matchingRange.maxFrameRate)
        let candidateDuration: CMTime
        if abs(clampedFPS.rounded() - clampedFPS) < 0.01 {
            candidateDuration = CMTime(value: 1, timescale: CMTimeScale(max(1, Int(clampedFPS.rounded()))))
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
