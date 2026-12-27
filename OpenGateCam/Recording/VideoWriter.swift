import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import simd
import VideoToolbox

// MARK: - Codec Option (H.264, HEVC 8-bit, HEVC 10-bit Main10)

enum VideoCodecOption: String, CaseIterable, Identifiable, Sendable {
    case hevc10Bit
    case hevc8Bit
    case h264

    var id: String { rawValue }

    var label: String {
        switch self {
        case .hevc10Bit: return "HEVC 10-bit"
        case .hevc8Bit: return "HEVC 8-bit"
        case .h264: return "H.264"
        }
    }

    var shortLabel: String {
        switch self {
        case .hevc10Bit: return "H.265 10b"
        case .hevc8Bit: return "H.265 8b"
        case .h264: return "H.264"
        }
    }

    var avCodecType: AVVideoCodecType {
        switch self {
        case .hevc10Bit, .hevc8Bit: return .hevc
        case .h264: return .h264
        }
    }

    var is10Bit: Bool {
        self == .hevc10Bit
    }
}

// MARK: - GOP Length Option

enum GOPLengthOption: Int, CaseIterable, Identifiable, Sendable {
    case allIntra = 1
    case gop12 = 12
    case gop24 = 24
    case gop30 = 30

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .allIntra: return "1 (All-I)"
        default: return "\(rawValue) frames"
        }
    }
}

// MARK: - Rich File Metadata (Readable in Windows Properties, MediaInfo, QuickTime & DaVinci Resolve)

struct VideoFileMetadata: Sendable {
    let title: String
    let codecDetail: String
    let colorSpaceDetail: String
    let gammaDetail: String
    let lensDetail: String
    let exposureSummary: String
    let fullComment: String
}

// MARK: - Writer Configuration

struct VideoWriterConfiguration {
    let clip: ClipDescriptor
    let fileType: AVFileType
    let width: Int
    let height: Int
    let codec: VideoCodecOption
    let bitrateMbps: Double
    let gopLength: GOPLengthOption
    let targetFPS: Double
    let colorMetadata: ColorMetadataTag
    let fileMetadata: VideoFileMetadata
    let recommendedAudioSettings: [String: Any]?
}

// MARK: - VideoWriter Errors

enum VideoWriterError: LocalizedError {
    case alreadyRecording
    case invalidDimensions
    case cannotAddVideoInput
    case startWritingFailed(Error?)
    case finishWritingFailed(Error?)
    case noFramesWritten

    var errorDescription: String? {
        switch self {
        case .alreadyRecording:
            return "Perekaman sedang berjalan."
        case .invalidDimensions:
            return "Dimensi output video tidak valid."
        case .cannotAddVideoInput:
            return "AVAssetWriter tidak dapat menambahkan input video untuk konfigurasi ini."
        case .startWritingFailed(let err):
            return "Gagal memulai AVAssetWriter: \(err?.localizedDescription ?? "Unknown error")"
        case .finishWritingFailed(let err):
            return "Gagal menyelesaikan file video: \(err?.localizedDescription ?? "Unknown error")"
        case .noFramesWritten:
            return "Tidak ada frame video yang sempat direkam."
        }
    }
}

// MARK: - VideoWriter (Clean Apple-Standard AVAssetWriter + 8/10-bit Zero-Copy Metal Pool)

final class VideoWriter {
    private let lock = NSLock()

    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var audioInput: AVAssetWriterInput?

    private var activeClip: ClipDescriptor?
    private var is10BitSession: Bool = false
    private var isWritingFlag: Bool = false
    private var hasStartedSession: Bool = false
    private var sessionStartPTS: CMTime = .invalid
    private var lastVideoPTS: CMTime = .invalid
    private var writtenVideoFrames: Int = 0

    var onFirstVideoFramePTS: ((Double) -> Void)?

    var isRecording: Bool {
        lock.lock()
        let active = isWritingFlag
        lock.unlock()
        return active
    }

    // MARK: - Start Recording

    func start(configuration: VideoWriterConfiguration) throws {
        lock.lock()
        defer { lock.unlock() }

        guard !isWritingFlag else {
            throw VideoWriterError.alreadyRecording
        }
        guard configuration.width > 0, configuration.height > 0 else {
            throw VideoWriterError.invalidDimensions
        }

        if FileManager.default.fileExists(atPath: configuration.clip.videoURL.path) {
            try? FileManager.default.removeItem(at: configuration.clip.videoURL)
        }

        let writer = try AVAssetWriter(outputURL: configuration.clip.videoURL, fileType: configuration.fileType)
        writer.metadata = Self.buildAssetMetadata(
            from: configuration.fileMetadata,
            fileType: configuration.fileType
        )

        let averageBitRate = Int(configuration.bitrateMbps * 1_000_000.0)
        var compressionProperties: [String: Any] = [
            AVVideoAverageBitRateKey: averageBitRate,
            AVVideoExpectedSourceFrameRateKey: configuration.targetFPS,
            AVVideoMaxKeyFrameIntervalKey: configuration.gopLength.rawValue
        ]

        switch configuration.codec {
        case .hevc10Bit:
            compressionProperties[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String
        case .hevc8Bit:
            compressionProperties[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main_AutoLevel as String
        case .h264:
            compressionProperties[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }

        let colorProperties: [String: Any]
        switch configuration.colorMetadata {
        case .rec709Neutral:
            colorProperties = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        case .displayP3:
            colorProperties = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_P3_D65,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        case .ituR2020:
            colorProperties = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020
            ]
        }

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: configuration.codec.avCodecType,
            AVVideoWidthKey: configuration.width,
            AVVideoHeightKey: configuration.height,
            AVVideoCompressionPropertiesKey: compressionProperties,
            AVVideoColorPropertiesKey: colorProperties
        ]

        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true

        guard writer.canAdd(vInput) else {
            throw VideoWriterError.cannotAddVideoInput
        }
        writer.add(vInput)

        let poolPixelFormat: OSType = configuration.codec.is10Bit
            ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            : kCVPixelFormatType_32BGRA

        let sourcePixelBufferAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: poolPixelFormat,
            kCVPixelBufferWidthKey as String: configuration.width,
            kCVPixelBufferHeightKey as String: configuration.height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vInput,
            sourcePixelBufferAttributes: sourcePixelBufferAttributes
        )

        let audioSettings = configuration.recommendedAudioSettings ?? Self.fallbackAudioSettings()
        let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        aInput.expectsMediaDataInRealTime = true
        if writer.canAdd(aInput) {
            writer.add(aInput)
            self.audioInput = aInput
        } else {
            self.audioInput = nil
        }

        guard writer.startWriting() else {
            throw VideoWriterError.startWritingFailed(writer.error)
        }

        self.assetWriter = writer
        self.videoInput = vInput
        self.pixelBufferAdaptor = adaptor
        self.activeClip = configuration.clip
        self.is10BitSession = configuration.codec.is10Bit
        self.hasStartedSession = false
        self.sessionStartPTS = .invalid
        self.lastVideoPTS = .invalid
        self.writtenVideoFrames = 0
        self.isWritingFlag = true
    }

    // MARK: - Append Video Frame

    @discardableResult
    func appendVideo(
        sourcePixelBuffer: CVPixelBuffer,
        presentationTime pts: CMTime,
        hostTimeSeconds: Double,
        homography: simd_float3x3,
        eisScale: Float,
        zoomScale: Float,
        pipeline: MetalPipeline
    ) -> Bool {
        var firstPTSCallbackToInvoke: (Double, (Double) -> Void)?

        lock.lock()
        guard isWritingFlag,
              let writer = assetWriter,
              let vInput = videoInput,
              let adaptor = pixelBufferAdaptor,
              writer.status == .writing else {
            lock.unlock()
            return false
        }

        if lastVideoPTS.isValid && CMTimeCompare(pts, lastVideoPTS) <= 0 {
            lock.unlock()
            return false
        }

        guard vInput.isReadyForMoreMediaData, let pool = adaptor.pixelBufferPool else {
            lock.unlock()
            return false
        }

        var pooledBuffer: CVPixelBuffer?
        let poolStatus = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pooledBuffer)
        guard poolStatus == kCVReturnSuccess, let dstBuffer = pooledBuffer else {
            lock.unlock()
            return false
        }

        let rendered = pipeline.renderForRecording(
            sourceBuffer: sourcePixelBuffer,
            destinationBuffer: dstBuffer,
            homography: homography,
            eisScale: eisScale,
            zoomScale: zoomScale,
            is10BitYCbCr: is10BitSession
        )
        guard rendered else {
            lock.unlock()
            return false
        }

        if !hasStartedSession {
            writer.startSession(atSourceTime: pts)
            sessionStartPTS = pts
            hasStartedSession = true
            if let cb = onFirstVideoFramePTS {
                firstPTSCallbackToInvoke = (hostTimeSeconds, cb)
            }
        }

        let appended = adaptor.append(dstBuffer, withPresentationTime: pts)
        if appended {
            lastVideoPTS = pts
            writtenVideoFrames += 1
        }
        lock.unlock()

        if let (seconds, cb) = firstPTSCallbackToInvoke {
            cb(seconds)
        }
        return appended
    }

    // MARK: - Append Audio

    func appendAudio(sampleBuffer: CMSampleBuffer) {
        lock.lock()
        defer { lock.unlock() }

        guard isWritingFlag,
              hasStartedSession,
              let writer = assetWriter,
              let aInput = audioInput,
              writer.status == .writing,
              aInput.isReadyForMoreMediaData else {
            return
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid, CMTimeCompare(pts, sessionStartPTS) >= 0 else { return }

        aInput.append(sampleBuffer)
    }

    // MARK: - Stop & Finalize

    func finish(completion: @escaping (Result<ClipDescriptor, Error>) -> Void) {
        lock.lock()
        guard isWritingFlag, let writer = assetWriter, let clip = activeClip else {
            lock.unlock()
            return
        }

        isWritingFlag = false
        let didStart = hasStartedSession
        let frameCount = writtenVideoFrames
        let vInput = videoInput
        let aInput = audioInput

        if writer.status == .writing {
            vInput?.markAsFinished()
            aInput?.markAsFinished()
        }

        assetWriter = nil
        videoInput = nil
        pixelBufferAdaptor = nil
        audioInput = nil
        activeClip = nil
        hasStartedSession = false
        sessionStartPTS = .invalid
        lastVideoPTS = .invalid
        writtenVideoFrames = 0
        lock.unlock()

        guard didStart, frameCount > 0 else {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: clip.videoURL)
            DispatchQueue.main.async {
                completion(.failure(VideoWriterError.noFramesWritten))
            }
            return
        }

        writer.finishWriting {
            DispatchQueue.main.async {
                if writer.status == .completed {
                    completion(.success(clip))
                } else {
                    completion(.failure(VideoWriterError.finishWritingFailed(writer.error)))
                }
            }
        }
    }

    private static func buildAssetMetadata(
        from meta: VideoFileMetadata,
        fileType: AVFileType
    ) -> [AVMetadataItem] {
        func makeItem(_ identifier: AVMetadataIdentifier, value: String) -> AVMutableMetadataItem {
            let item = AVMutableMetadataItem()
            item.identifier = identifier
            item.value = value as NSString
            item.dataType = kCMMetadataBaseDataType_UTF8 as String
            return item
        }

        let isoDate = ISO8601DateFormatter().string(from: Date())
        let softwareStr = "OpenGateCam iOS | \(meta.codecDetail) | \(meta.gammaDetail)"

        var items: [AVMetadataItem] = [
            makeItem(.commonIdentifierTitle, value: meta.title),
            makeItem(.commonIdentifierDescription, value: meta.fullComment),
            makeItem(.commonIdentifierSoftware, value: softwareStr),
            makeItem(.commonIdentifierMake, value: "Apple"),
            makeItem(.commonIdentifierModel, value: "iPhone 11 Pro (\(meta.lensDetail))"),
            makeItem(.commonIdentifierCreationDate, value: isoDate)
        ]

        if fileType == .mov {
            items.append(contentsOf: [
                makeItem(.quickTimeMetadataComment, value: meta.fullComment),
                makeItem(.quickTimeMetadataDescription, value: meta.fullComment),
                makeItem(.quickTimeMetadataSoftware, value: softwareStr),
                makeItem(.quickTimeMetadataMake, value: "Apple"),
                makeItem(.quickTimeMetadataModel, value: "iPhone 11 Pro"),
                makeItem(.quickTimeUserDataComment, value: meta.fullComment)
            ])
        } else {
            // MP4 iTunes/ISO atoms (read directly by Windows Explorer Properties -> Details -> Comments & MediaInfo!)
            items.append(contentsOf: [
                makeItem(.iTunesMetadataUserComment, value: meta.fullComment),
                makeItem(.iTunesMetadataDescription, value: meta.fullComment),
                makeItem(.iTunesMetadataEncodingTool, value: softwareStr)
            ])
        }

        return items
    }

    private static func fallbackAudioSettings() -> [String: Any] {
        let session = AVAudioSession.sharedInstance()
        let channels = max(1, min(2, session.inputNumberOfChannels))
        let sampleRate = session.sampleRate > 0 ? session.sampleRate : 48_000.0
        return [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVNumberOfChannelsKey: channels,
            AVSampleRateKey: sampleRate,
            AVEncoderBitRateKey: channels == 2 ? 256_000 : 128_000
        ]
    }
}
