import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import QuartzCore
import UIKit

// MARK: - Active Session Configuration Snapshot

struct CameraConfigurationSnapshot: Sendable {
    let lens: CameraLens
    let captureMode: CaptureMode
    let formatOption: CameraFormatOption
    let actualFPS: Double
    let supportedFPSPresets: [Double]
    let unlockedFormats: [CameraFormatOption]
    let colorSpaceName: String
    let stabilizationLabel: String
    let isOpenGate4by3: Bool
}

// MARK: - CameraEngine Errors

enum CameraEngineError: LocalizedError {
    case deviceUnavailable(CameraLens)
    case formatUnavailable
    case audioInputFailed(Error)
    case videoInputFailed(Error)
    case lockFailed(Error)

    var errorDescription: String? {
        switch self {
        case .deviceUnavailable(let lens):
            return "Lensa fisik \(lens.label) tidak ditemukan di perangkat ini."
        case .formatUnavailable:
            return "Format Open Gate 4:3 tidak tersedia pada lensa terpilih."
        case .audioInputFailed(let error):
            return "Gagal inisialisasi input audio: \(error.localizedDescription)"
        case .videoInputFailed(let error):
            return "Gagal inisialisasi input kamera: \(error.localizedDescription)"
        case .lockFailed(let error):
            return "Gagal mengunci konfigurasi kamera: \(error.localizedDescription)"
        }
    }
}

// MARK: - CameraEngine

final class CameraEngine: NSObject {
    let session = AVCaptureSession()

    private let sessionQueue = DispatchQueue(label: "com.opengatecam.session", qos: .userInitiated)
    private let videoDataQueue = DispatchQueue(label: "com.opengatecam.videoData", qos: .userInteractive)
    private let audioDataQueue = DispatchQueue(label: "com.opengatecam.audioData", qos: .userInitiated)

    private var currentVideoDevice: AVCaptureDevice?
    private var currentVideoInput: AVCaptureDeviceInput?
    private var currentAudioInput: AVCaptureDeviceInput?

    private let videoDataOutput = AVCaptureVideoDataOutput()
    private let audioDataOutput = AVCaptureAudioDataOutput()

    private var isConfigured = false
    private var isRotationLocked = false
    private var currentRotationAngle: CGFloat = 0.0

    // Telemetry throttling (~4 Hz)
    private var lastTelemetryTime: CFTimeInterval = 0
    private var frameCounterWindowStart: CFTimeInterval = 0
    private var framesInWindow: Int = 0

    // Callbacks (set once during AppState wiring)
    var onVideoSampleBuffer: ((CMSampleBuffer) -> Void)?
    var onAudioSampleBuffer: ((CMSampleBuffer) -> Void)?
    var onDroppedFrame: (() -> Void)?
    var onTelemetryUpdate: ((Float, Double, Double) -> Void)? // (iso, shutterSeconds, measuredFPS)

    override init() {
        super.init()
        // Rule #4: Never let AVCaptureSession overwrite app audio session / external mic routing.
        session.automaticallyConfiguresApplicationAudioSession = false
        // Allow manual P3 D65 activeColorSpace configuration without AVFoundation throwing.
        session.automaticallyConfiguresCaptureDeviceForWideColor = false
    }

    // MARK: - Device Discovery

    static func discoverAvailableLenses() -> [CameraLens] {
        CameraLens.allCases.filter { $0.physicalDevice() != nil }
    }

    // MARK: - Audio Session Setup (Phase 1 Foundation)

    private func configureAudioSessionIfNeeded() {
        let audioSession = AVAudioSession.sharedInstance()
        do {
            try audioSession.setCategory(
                .playAndRecord,
                mode: .videoRecording,
                options: [.allowBluetooth, .defaultToSpeaker]
            )
            try audioSession.setPreferredSampleRate(48_000)
            try audioSession.setActive(true)
        } catch {
            // Non-fatal in Phase 1; camera video still functions if mic permission was denied.
        }
    }

    // MARK: - Session Configuration & Switching

    func configureAndStart(
        lens: CameraLens,
        mode: CaptureMode,
        targetFPS: Double,
        unlockedFormatID: Int?,
        interfaceOrientation: UIInterfaceOrientation,
        completion: @escaping (Result<CameraConfigurationSnapshot, Error>) -> Void
    ) {
        let desiredAngle = Self.rotationAngle(for: interfaceOrientation)
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.currentRotationAngle = desiredAngle
            self.configureAudioSessionIfNeeded()

            do {
                let snapshot = try self.applyConfigurationLocked(
                    lens: lens,
                    mode: mode,
                    targetFPS: targetFPS,
                    unlockedFormatID: unlockedFormatID
                )
                if !self.session.isRunning {
                    self.session.startRunning()
                }
                DispatchQueue.main.async {
                    completion(.success(snapshot))
                }
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }

    func reconfigure(
        lens: CameraLens,
        mode: CaptureMode,
        targetFPS: Double,
        unlockedFormatID: Int?,
        interfaceOrientation: UIInterfaceOrientation,
        completion: @escaping (Result<CameraConfigurationSnapshot, Error>) -> Void
    ) {
        let desiredAngle = Self.rotationAngle(for: interfaceOrientation)
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.currentRotationAngle = desiredAngle

            do {
                let snapshot = try self.applyConfigurationLocked(
                    lens: lens,
                    mode: mode,
                    targetFPS: targetFPS,
                    unlockedFormatID: unlockedFormatID
                )
                DispatchQueue.main.async {
                    completion(.success(snapshot))
                }
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }

    func stopSession() {
        sessionQueue.async { [weak self] in
            guard let self, self.session.isRunning else { return }
            self.session.stopRunning()
        }
    }

    func resumeSessionIfConfigured() {
        sessionQueue.async { [weak self] in
            guard let self, self.isConfigured, !self.session.isRunning else { return }
            self.session.startRunning()
        }
    }

    /// Updates iOS 17 `videoRotationAngle` when rotating between Landscape Left & Landscape Right.
    /// Ignored while recording is active so video frame orientation never flips mid-clip.
    func updateInterfaceOrientation(_ orientation: UIInterfaceOrientation) {
        let angle = Self.rotationAngle(for: orientation)
        sessionQueue.async { [weak self] in
            guard let self, !self.isRotationLocked else { return }
            self.currentRotationAngle = angle
            self.applyRotationAngleToVideoConnection(angle)
        }
    }

    func setRotationLocked(_ locked: Bool) {
        sessionQueue.async { [weak self] in
            self?.isRotationLocked = locked
        }
    }

    func recommendedAudioSettings(for fileType: AVFileType) -> [String: Any]? {
        guard let settings = audioDataOutput.recommendedAudioSettingsForAssetWriter(
            writingTo: fileType
        ) as? [String: Any], !settings.isEmpty else {
            return nil
        }
        return settings
    }

    /// Maps landscape UI orientation to rear camera `AVCaptureConnection.videoRotationAngle` (iOS 17+).
    /// Rear camera native sensor buffer (`0°`) aligns with `.landscapeRight` (Lightning port on right).
    static func rotationAngle(for orientation: UIInterfaceOrientation) -> CGFloat {
        switch orientation {
        case .landscapeLeft:
            return 180.0
        case .landscapeRight:
            return 0.0
        default:
            return 0.0
        }
    }

    // MARK: - Core Configuration (Must run on `sessionQueue`)

    private func applyConfigurationLocked(
        lens: CameraLens,
        mode: CaptureMode,
        targetFPS: Double,
        unlockedFormatID: Int?
    ) throws -> CameraConfigurationSnapshot {
        guard let device = lens.physicalDevice() else {
            throw CameraEngineError.deviceUnavailable(lens)
        }

        let unlocked = FormatCatalog.unlockedFormats(for: device)
        let chosenPair: (format: AVCaptureDevice.Format, option: CameraFormatOption)

        if mode.isOpenGatePreset {
            guard let bestOG = FormatCatalog.bestOpenGateFormat(for: device, preferredFPS: targetFPS) else {
                throw CameraEngineError.formatUnavailable
            }
            chosenPair = bestOG
        } else {
            if let requestedID = unlockedFormatID,
               requestedID >= 0,
               requestedID < device.formats.count,
               let matchedOption = unlocked.first(where: { $0.id == requestedID }) {
                chosenPair = (device.formats[requestedID], matchedOption)
            } else if let firstOption = unlocked.first, firstOption.id < device.formats.count {
                chosenPair = (device.formats[firstOption.id], firstOption)
            } else {
                throw CameraEngineError.formatUnavailable
            }
        }

        session.beginConfiguration()
        defer { session.commitConfiguration() }

        // Mandatory when configuring `device.activeFormat` directly.
        session.sessionPreset = .inputPriority

        // 1. Switch physical video input if needed
        if currentVideoDevice?.uniqueID != device.uniqueID {
            if let existingInput = currentVideoInput {
                session.removeInput(existingInput)
                currentVideoInput = nil
            }
            let newInput: AVCaptureDeviceInput
            do {
                newInput = try AVCaptureDeviceInput(device: device)
            } catch {
                throw CameraEngineError.videoInputFailed(error)
            }
            guard session.canAddInput(newInput) else {
                throw CameraEngineError.deviceUnavailable(lens)
            }
            session.addInput(newInput)
            currentVideoInput = newInput
            currentVideoDevice = device
        }

        // 2. Attach video output once
        if !session.outputs.contains(videoDataOutput) {
            videoDataOutput.alwaysDiscardsLateVideoFrames = true
            videoDataOutput.setSampleBufferDelegate(self, queue: videoDataQueue)
            if session.canAddOutput(videoDataOutput) {
                session.addOutput(videoDataOutput)
            }
        }

        // Request 8-bit 4:2:0 YCbCr bi-planar format (native A13 ISP readout, zero-copy to Metal)
        let preferredSubType = chosenPair.option.mediaSubType
        if videoDataOutput.availableVideoPixelFormatTypes.contains(preferredSubType) {
            videoDataOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: preferredSubType
            ]
        } else {
            videoDataOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            ]
        }

        // 3. Attach audio input & output once (non-fatal if audio unavailable)
        if currentAudioInput == nil,
           let audioDevice = AVCaptureDevice.default(for: .audio),
           let audioInput = try? AVCaptureDeviceInput(device: audioDevice),
           session.canAddInput(audioInput) {
            session.addInput(audioInput)
            currentAudioInput = audioInput
        }

        if !session.outputs.contains(audioDataOutput) {
            audioDataOutput.setSampleBufferDelegate(self, queue: audioDataQueue)
            if session.canAddOutput(audioDataOutput) {
                session.addOutput(audioDataOutput)
            }
        }

        // 4. Lock device and apply activeFormat, FPS, P3 D65, HDR OFF, Global Tone Mapping OFF
        let colorSpaceName: String
        let actualFPS: Double
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }

            device.activeFormat = chosenPair.format

            // Disable ISP HDR & global tone mapping for clean manual / future Log pipeline
            device.automaticallyAdjustsVideoHDREnabled = false
            if device.activeFormat.isVideoHDRSupported {
                device.isVideoHDREnabled = false
            }
            if device.activeFormat.isGlobalToneMappingSupported {
                device.isGlobalToneMappingEnabled = false
            }

            // Select Display P3 D65 when supported
            if device.activeFormat.supportedColorSpaces.contains(.P3_D65) {
                device.activeColorSpace = .P3_D65
                colorSpaceName = "P3 D65"
            } else {
                device.activeColorSpace = .sRGB
                colorSpaceName = "Rec.709 / sRGB"
            }

            // Safely clamp frame duration within format's supported range
            let (frameDuration, clampedFPS) = FormatCatalog.clampedFrameDuration(
                for: targetFPS,
                in: chosenPair.format
            )
            device.activeVideoMinFrameDuration = frameDuration
            device.activeVideoMaxFrameDuration = frameDuration
            actualFPS = clampedFPS
        } catch {
            throw CameraEngineError.lockFailed(error)
        }

        // 5. Configure video connection: stabilization strictly OFF in Open Gate 4:3, plus iOS 17 rotation angle
        let stabilizationLabel: String
        if let videoConnection = videoDataOutput.connection(with: .video) {
            if chosenPair.option.isOpenGate4by3 {
                videoConnection.preferredVideoStabilizationMode = .off
                stabilizationLabel = "Off (Open Gate)"
            } else {
                // Phase 1 defaults ISP stabilization to Off; Phase 2/Settings adds optional 16:9 fallback.
                videoConnection.preferredVideoStabilizationMode = .off
                stabilizationLabel = "Off"
            }
            if videoConnection.isVideoRotationAngleSupported(currentRotationAngle) {
                videoConnection.videoRotationAngle = currentRotationAngle
            }
            if videoConnection.isCameraIntrinsicMatrixDeliverySupported {
                videoConnection.isCameraIntrinsicMatrixDeliveryEnabled = true
            }
        } else {
            stabilizationLabel = "Off"
        }

        isConfigured = true
        let fpsPresets = FormatCatalog.supportedFPSPresets(for: chosenPair.format)

        return CameraConfigurationSnapshot(
            lens: lens,
            captureMode: mode,
            formatOption: chosenPair.option,
            actualFPS: actualFPS,
            supportedFPSPresets: fpsPresets,
            unlockedFormats: unlocked,
            colorSpaceName: colorSpaceName,
            stabilizationLabel: stabilizationLabel,
            isOpenGate4by3: chosenPair.option.isOpenGate4by3
        )
    }

    private func applyRotationAngleToVideoConnection(_ angle: CGFloat) {
        guard let connection = videoDataOutput.connection(with: .video) else { return }
        if connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
    }
}

// MARK: - AVCaptureVideoDataOutputSampleBufferDelegate & Audio Delegate

extension CameraEngine: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        if output === videoDataOutput {
            autoreleasepool {
                onVideoSampleBuffer?(sampleBuffer)
                emitThrottledTelemetryIfNeeded()
            }
        } else if output === audioDataOutput {
            onAudioSampleBuffer?(sampleBuffer)
        }
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didDrop sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        if output === videoDataOutput {
            onDroppedFrame?()
        }
    }

    private func emitThrottledTelemetryIfNeeded() {
        let now = CACurrentMediaTime()
        if frameCounterWindowStart == 0 {
            frameCounterWindowStart = now
        }
        framesInWindow += 1

        guard now - lastTelemetryTime >= 0.25 else { return }
        let elapsed = now - frameCounterWindowStart
        let measuredFPS = elapsed > 0 ? Double(framesInWindow) / elapsed : 0

        if elapsed >= 1.0 {
            frameCounterWindowStart = now
            framesInWindow = 0
        }
        lastTelemetryTime = now

        guard let device = currentVideoDevice else { return }
        let iso = device.iso
        let shutter = CMTimeGetSeconds(device.exposureDuration)
        onTelemetryUpdate?(iso, shutter, measuredFPS)
    }
}
