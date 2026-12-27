import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

// MARK: - Codec Option (Phase 1: H.264 & HEVC 8-bit; Phase 3/4 adds HEVC 10-bit Main10)

enum VideoCodecOption: String, CaseIterable, Identifiable, Sendable {
    case hevc8Bit
    case h264

    var id: String { rawValue }

    var label: String {
        switch self {
        case .hevc8Bit: return "HEVC"
        case .h264: return "H.264"
        }
    }

    var avCodecType: AVVideoCodecType {
        switch self {
        case .hevc8Bit: return .hevc
        case .h264: return .h264
        }
    }
}

// MARK: - Writer Configuration

struct VideoWriterConfiguration {
    let clip: ClipDescriptor
    let fileType: AVFileType
    let width: Int
    let height: Int
    let codec: VideoCodecOption
    let bitrateMbps: Double
    let targetFPS: Double
    let useP3ColorProperties: Bool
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

// MARK: - VideoWriter (AVAssetWriter + Pooled Metal-Compatible CVPixelBuffer)

final class VideoWriter {
    private let lock = NSLock()

    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var audioInput: AVAssetWriterInput?

    private var activeClip: ClipDescriptor?
    private var isWritingFlag: Bool = false
    private var hasStartedSession: Bool = false
    private var sessionStartPTS: CMTime = .invalid
    private var lastVideoPTS: CMTime = .invalid
    private var writtenVideoFrames: Int = 0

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

        // Ensure target URL does not already exist
        if FileManager.default.fileExists(atPath: configuration.clip.videoURL.path) {
            try? FileManager.default.removeItem(at: configuration.clip.videoURL)
        }

        let writer = try AVAssetWriter(outputURL: configuration.clip.videoURL, fileType: configuration.fileType)

        // Video compression properties
        let averageBitRate = Int(configuration.bitrateMbps * 1_000_000.0)
        let gopFrames = max(1, Int(configuration.targetFPS.rounded()))
        var compressionProperties: [String: Any] = [
            AVVideoAverageBitRateKey: averageBitRate,
            AVVideoExpectedSourceFrameRateKey: configuration.targetFPS,
            AVVideoMaxKeyFrameIntervalKey: gopFrames
        ]
        if configuration.codec == .h264 {
            compressionProperties[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }

        let colorProperties: [String: Any]
        if configuration.useP3ColorProperties {
            colorProperties = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_P3_D65,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        } else {
            colorProperties = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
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

        // Zero-copy Metal-compatible IOSurface pixel buffer pool
        let sourcePixelBufferAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: configuration.width,
            kCVPixelBufferHeightKey as String: configuration.height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vInput,
            sourcePixelBufferAttributes: sourcePixelBufferAttributes
        )

        // Audio input (recommended settings from AVCaptureAudioDataOutput or safe AAC fallback)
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
        self.hasStartedSession = false
        self.sessionStartPTS = .invalid
        self.lastVideoPTS = .invalid
        self.writtenVideoFrames = 0
        self.isWritingFlag = true
    }

    // MARK: - Append Video Frame (Single-Pass Metal -> Pooled PixelBuffer)

    /// Renders `sourcePixelBuffer` directly into the writer's pooled `CVPixelBuffer` via `MetalPipeline`
    /// and appends it to `AVAssetWriter`. Returns `false` if the frame was dropped (encoder busy).
    @discardableResult
    func appendVideo(
        sourcePixelBuffer: CVPixelBuffer,
        presentationTime pts: CMTime,
        pipeline: MetalPipeline
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        guard isWritingFlag,
              let writer = assetWriter,
              let vInput = videoInput,
              let adaptor = pixelBufferAdaptor,
              writer.status == .writing else {
            return false
        }

        // Guarantee strictly monotonic PTS
        if lastVideoPTS.isValid && CMTimeCompare(pts, lastVideoPTS) <= 0 {
            return false
        }

        guard vInput.isReadyForMoreMediaData else {
            return false
        }

        guard let pool = adaptor.pixelBufferPool else {
            return false
        }

        var pooledBuffer: CVPixelBuffer?
        let poolStatus = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pooledBuffer)
        guard poolStatus == kCVReturnSuccess, let dstBuffer = pooledBuffer else {
            return false
        }

        // Single-pass GPU YCbCr -> BGRA (+ Catmull-Rom downscale when 4K -> 3K/2K)
        guard pipeline.renderForRecording(sourceBuffer: sourcePixelBuffer, destinationBuffer: dstBuffer) else {
            return false
        }

        if !hasStartedSession {
            writer.startSession(atSourceTime: pts)
            sessionStartPTS = pts
            hasStartedSession = true
        }

        let appended = adaptor.append(dstBuffer, withPresentationTime: pts)
        if appended {
            lastVideoPTS = pts
            writtenVideoFrames += 1
        }
        return appended
    }

    // MARK: - Append Audio SampleBuffer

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
        guard pts.isValid, CMTimeCompare(pts, sessionStartPTS) >= 0 else {
            return
        }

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

        // Clear active references before unlocking so no subsequent appends touch this writer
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
