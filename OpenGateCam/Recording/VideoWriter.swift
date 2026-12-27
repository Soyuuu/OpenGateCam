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
    let embedCAMMTrack: Bool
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

// MARK: - VideoWriter (AVAssetWriter + 8/10-bit Metal Pool + Embedded CAMM Gyro Track)

final class VideoWriter {
    private let lock = NSLock()

    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var audioInput: AVAssetWriterInput?
    private var cammMetadataInput: AVAssetWriterInput?
    private var cammFormatDescription: CMFormatDescription?

    private var activeClip: ClipDescriptor?
    private var is10BitSession: Bool = false
    private var isWritingFlag: Bool = false
    private var hasStartedSession: Bool = false
    private var sessionStartPTS: CMTime = .invalid
    private var lastVideoPTS: CMTime = .invalid
    private var lastMetaPTS: CMTime = .invalid
    private var writtenVideoFrames: Int = 0
    private var isCAMMEmbeddedActive: Bool = false

    var onFirstVideoFramePTS: ((Double) -> Void)?

    var isRecording: Bool {
        lock.lock()
        let active = isWritingFlag
        lock.unlock()
        return active
    }

    var isEmbeddingCAMM: Bool {
        lock.lock()
        let active = isCAMMEmbeddedActive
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

        // Zero-copy Metal-compatible IOSurface pixel buffer pool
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

        // Audio input
        let audioSettings = configuration.recommendedAudioSettings ?? Self.fallbackAudioSettings()
        let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        aInput.expectsMediaDataInRealTime = true
        if writer.canAdd(aInput) {
            writer.add(aInput)
            self.audioInput = aInput
        } else {
            self.audioInput = nil
        }

        // Optional Embedded CAMM ('camm') Gyro/Accel Timed Metadata Track (Gyroflow / telemetry-parser compatible)
        self.cammMetadataInput = nil
        self.cammFormatDescription = nil
        self.isCAMMEmbeddedActive = false
        if configuration.embedCAMMTrack, let cammDesc = Self.makeCAMMFormatDescription() {
            let mInput = AVAssetWriterInput(
                mediaType: .metadata,
                outputSettings: nil,
                sourceFormatHint: cammDesc
            )
            mInput.expectsMediaDataInRealTime = true
            if writer.canAdd(mInput) {
                writer.add(mInput)
                self.cammMetadataInput = mInput
                self.cammFormatDescription = cammDesc
                self.isCAMMEmbeddedActive = true
            }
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
        self.lastMetaPTS = .invalid
        self.writtenVideoFrames = 0
        self.isWritingFlag = true
    }

    // MARK: - Append Video Frame

    @discardableResult
    func appendVideo(
        sourcePixelBuffer: CVPixelBuffer,
        presentationTime pts: CMTime,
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
                firstPTSCallbackToInvoke = (CMTimeGetSeconds(pts), cb)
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

    // MARK: - Append Embedded CAMM IMU Packets (Type 2 Gyro + Type 3 Accel)

    func appendCAMMMotionSample(_ sample: IMUMotionSample) {
        lock.lock()
        defer { lock.unlock() }

        guard isWritingFlag,
              hasStartedSession,
              isCAMMEmbeddedActive,
              let writer = assetWriter,
              let mInput = cammMetadataInput,
              let formatDesc = cammFormatDescription,
              writer.status == .writing,
              mInput.isReadyForMoreMediaData else {
            return
        }

        let gyroPTS = CMTime(seconds: sample.timestamp, preferredTimescale: 1_000_000)
        guard gyroPTS.isValid, CMTimeCompare(gyroPTS, sessionStartPTS) >= 0 else { return }
        if lastMetaPTS.isValid && CMTimeCompare(gyroPTS, lastMetaPTS) <= 0 {
            return
        }

        // CAMM Type 2: Gyroscope (rad/s)
        let gx = Float(sample.rotationRate.x)
        let gy = Float(sample.rotationRate.y)
        let gz = Float(sample.rotationRate.z)
        if let gyroBuf = Self.makeCAMMSampleBuffer(
            type: 2, x: gx, y: gy, z: gz,
            pts: gyroPTS,
            formatDescription: formatDesc
        ), mInput.isReadyForMoreMediaData {
            if mInput.append(gyroBuf) {
                lastMetaPTS = gyroPTS
            }
        }

        // CAMM Type 3: Acceleration (m/s^2 -> g * 9.80665) with +100us offset for strictly monotonic PTS
        let accelPTS = CMTimeAdd(gyroPTS, CMTime(value: 100, timescale: 1_000_000))
        let ax = Float(sample.totalAcceleration.x * 9.80665)
        let ay = Float(sample.totalAcceleration.y * 9.80665)
        let az = Float(sample.totalAcceleration.z * 9.80665)
        if let accelBuf = Self.makeCAMMSampleBuffer(
            type: 3, x: ax, y: ay, z: az,
            pts: accelPTS,
            formatDescription: formatDesc
        ), mInput.isReadyForMoreMediaData {
            if mInput.append(accelBuf) {
                lastMetaPTS = accelPTS
            }
        }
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
        let mInput = cammMetadataInput

        if writer.status == .writing {
            vInput?.markAsFinished()
            aInput?.markAsFinished()
            mInput?.markAsFinished()
        }

        assetWriter = nil
        videoInput = nil
        pixelBufferAdaptor = nil
        audioInput = nil
        cammMetadataInput = nil
        cammFormatDescription = nil
        activeClip = nil
        hasStartedSession = false
        isCAMMEmbeddedActive = false
        sessionStartPTS = .invalid
        lastVideoPTS = .invalid
        lastMetaPTS = .invalid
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

    // MARK: - CAMM Binary Serialization Helpers

    private static func makeCAMMFormatDescription() -> CMFormatDescription? {
        // FourCC 'camm' = 0x63616D6D
        let cammFourCC: FourCharCode = 0x63616D6D
        var desc: CMFormatDescription?
        let status = CMFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            mediaType: kCMMediaType_Metadata,
            mediaSubType: cammFourCC,
            extensions: nil,
            formatDescriptionOut: &desc
        )
        guard status == noErr else { return nil }
        return desc
    }

    private static func makeCAMMSampleBuffer(
        type packetType: UInt16,
        x: Float,
        y: Float,
        z: Float,
        pts: CMTime,
        formatDescription: CMFormatDescription
    ) -> CMSampleBuffer? {
        // 16-byte Little-Endian CAMM payload: uint16 reserved(0), uint16 type, float32 x, float32 y, float32 z
        var payload = Data(capacity: 16)
        var reserved: UInt16 = 0
        var typeLE = packetType.littleEndian
        var xBits = x.bitPattern.littleEndian
        var yBits = y.bitPattern.littleEndian
        var zBits = z.bitPattern.littleEndian

        withUnsafeBytes(of: &reserved) { payload.append(contentsOf: $0) }
        withUnsafeBytes(of: &typeLE) { payload.append(contentsOf: $0) }
        withUnsafeBytes(of: &xBits) { payload.append(contentsOf: $0) }
        withUnsafeBytes(of: &yBits) { payload.append(contentsOf: $0) }
        withUnsafeBytes(of: &zBits) { payload.append(contentsOf: $0) }

        let byteCount = payload.count
        var blockBuffer: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard createStatus == kCMBlockBufferNoErr, let block = blockBuffer else { return nil }

        let copyStatus = payload.withUnsafeBytes { rawPtr -> OSStatus in
            guard let base = rawPtr.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: byteCount
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 100),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sampleSize = byteCount
        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr else { return nil }
        return sampleBuffer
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
