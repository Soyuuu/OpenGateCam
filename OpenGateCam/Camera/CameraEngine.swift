import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import QuartzCore
import simd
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
    let activeNativeStabilization: NativeISPStabilizationMode
    let supportedNativeStabilizations: [NativeISPStabilizationMode]
    let isOpenGate4by3: Bool
    let bounds: DeviceControlBounds
}

// MARK: - Live Telemetry Packet

struct CameraTelemetry: Sendable {
    let iso: Float
    let shutterSeconds: Double
    let wbKelvin: Float
    let wbTint: Float
    let focusPosition: Float
    let measuredFPS: Double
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
            return "Format yang diminta tidak tersedia pada lensa terpilih."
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
    private var currentBaseFPS: Double = 24.0
    private var currentManualParams = ManualControlParameters()
    private var activeHorizontalFOV: Float = 66.0

    private var lastTelemetryTime: CFTimeInterval = 0
    private var frameCounterWindowStart: CFTimeInterval = 0
    private var framesInWindow: Int = 0

    // Callbacks
    var onVideoSampleBuffer: ((CMSampleBuffer, Float, simd_float3x3?) -> Void)?
    var onAudioSampleBuffer: ((CMSampleBuffer) -> Void)?
    var onDroppedFrame: (() -> Void)?
    var onTelemetryUpdate: ((CameraTelemetry) -> Void)?

    override init() {
        super.init()
        // Rule #4: Never let AVCaptureSession overwrite app audio session / external mic routing.
        session.automaticallyConfiguresApplicationAudioSession = false
        // Allow manual Display P3 D65 activeColorSpace configuration.
        session.automaticallyConfiguresCaptureDeviceForWideColor = false
    }

    static func discoverAvailableLenses() -> [CameraLens] {
        CameraLens.allCases.filter { $0.physicalDevice() != nil }
    }

    // MARK: - Session Configuration & Reconfiguration

    func configureAndStart(
        lens: CameraLens,
        mode: CaptureMode,
        targetFPS: Double,
        unlockedFormatID: Int?,
        nativeStabilization: NativeISPStabilizationMode,
        manualParams: ManualControlParameters,
        interfaceOrientation: UIInterfaceOrientation,
        completion: @escaping (Result<CameraConfigurationSnapshot, Error>) -> Void
    ) {
        let desiredAngle = Self.rotationAngle(for: interfaceOrientation)
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.currentRotationAngle = desiredAngle
            self.currentManualParams = manualParams
            self.currentBaseFPS = targetFPS

            do {
                let snapshot = try self.applyConfigurationLocked(
                    lens: lens,
                    mode: mode,
                    targetFPS: targetFPS,
                    unlockedFormatID: unlockedFormatID,
                    nativeStabilization: nativeStabilization,
                    manualParams: manualParams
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
        nativeStabilization: NativeISPStabilizationMode,
        manualParams: ManualControlParameters,
        interfaceOrientation: UIInterfaceOrientation,
        completion: @escaping (Result<CameraConfigurationSnapshot, Error>) -> Void
    ) {
        let desiredAngle = Self.rotationAngle(for: interfaceOrientation)
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.currentRotationAngle = desiredAngle
            self.currentManualParams = manualParams
            self.currentBaseFPS = targetFPS

            do {
                let snapshot = try self.applyConfigurationLocked(
                    lens: lens,
                    mode: mode,
                    targetFPS: targetFPS,
                    unlockedFormatID: unlockedFormatID,
                    nativeStabilization: nativeStabilization,
                    manualParams: manualParams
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

    /// Live lightweight manual control update (can run during preview or recording without reconfiguring session).
    func applyManualControls(
        _ params: ManualControlParameters,
        baseFPS: Double,
        completion: ((Double) -> Void)? = nil
    ) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentVideoDevice else { return }
            self.currentManualParams = params
            self.currentBaseFPS = baseFPS

            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                let actualFPS = ManualControls.apply(params, baseFPS: baseFPS, to: device)
                if let completion {
                    DispatchQueue.main.async { completion(actualFPS) }
                }
            } catch {
                // Ignore transient lock failure
            }
        }
    }

    /// Tap-to-focus / tap-to-expose at normalized point in `[0, 1]`.
    func setPointOfInterest(_ normalizedPoint: CGPoint, lockExposure: Bool = false) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentVideoDevice else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }

                if device.isFocusPointOfInterestSupported && !self.currentManualParams.isFocusManual {
                    device.focusPointOfInterest = normalizedPoint
                    if device.isFocusModeSupported(.autoFocus) {
                        device.focusMode = .autoFocus
                    }
                }
                if device.isExposurePointOfInterestSupported && !self.currentManualParams.isExposureManual {
                    device.exposurePointOfInterest = normalizedPoint
                    if device.isExposureModeSupported(lockExposure ? .autoExpose : .continuousAutoExposure) {
                        device.exposureMode = lockExposure ? .autoExpose : .continuousAutoExposure
                    }
                }
            } catch {
                // Non-fatal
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

    static func rotationAngle(for orientation: UIInterfaceOrientation) -> CGFloat {
        switch orientation {
        case .landscapeLeft: return 180.0
        case .landscapeRight: return 0.0
        default: return 0.0
        }
    }

    // MARK: - Core Configuration (`sessionQueue`)

    private func applyConfigurationLocked(
        lens: CameraLens,
        mode: CaptureMode,
        targetFPS: Double,
        unlockedFormatID: Int?,
        nativeStabilization: NativeISPStabilizationMode,
        manualParams: ManualControlParameters
    ) throws -> CameraConfigurationSnapshot {
        guard let device = lens.physicalDevice() else {
            throw CameraEngineError.deviceUnavailable(lens)
        }

        let unlocked = FormatCatalog.unlockedFormats(for: device)
        let chosenPair: (format: AVCaptureDevice.Format, option: CameraFormatOption)

        switch mode {
        case .openGate4K, .openGate3K, .openGate2K:
            guard let bestOG = FormatCatalog.bestOpenGateFormat(for: device, preferredFPS: targetFPS) else {
                throw CameraEngineError.formatUnavailable
            }
            chosenPair = bestOG
        case .uhd16x9:
            guard let best4K = FormatCatalog.best16x9Format(for: device, targetWidth: 3840, preferredFPS: targetFPS) else {
                throw CameraEngineError.formatUnavailable
            }
            chosenPair = best4K
        case .fhd16x9:
            guard let best1080 = FormatCatalog.best16x9Format(for: device, targetWidth: 1920, preferredFPS: targetFPS) else {
                throw CameraEngineError.formatUnavailable
            }
            chosenPair = best1080
        case .allUnlocked:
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

        session.sessionPreset = .inputPriority

        // 1. Physical video input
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

        // 2. Video output
        if !session.outputs.contains(videoDataOutput) {
            videoDataOutput.alwaysDiscardsLateVideoFrames = true
            videoDataOutput.setSampleBufferDelegate(self, queue: videoDataQueue)
            if session.canAddOutput(videoDataOutput) {
                session.addOutput(videoDataOutput)
            }
        }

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

        // 3. Audio input & output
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

        // 4. Configure device format, color space, HDR/GTM off, and manual controls
        let colorSpaceName: String
        let actualFPS: Double
        let bounds: DeviceControlBounds
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }

            device.activeFormat = chosenPair.format

            device.automaticallyAdjustsVideoHDREnabled = false
            if device.activeFormat.isVideoHDRSupported {
                device.isVideoHDREnabled = false
            }
            if device.activeFormat.isGlobalToneMappingSupported {
                device.isGlobalToneMappingEnabled = false
            }

            if device.activeFormat.supportedColorSpaces.contains(.P3_D65) {
                device.activeColorSpace = .P3_D65
                colorSpaceName = "P3 D65"
            } else {
                device.activeColorSpace = .sRGB
                colorSpaceName = "Rec.709 / sRGB"
            }

            actualFPS = ManualControls.apply(manualParams, baseFPS: targetFPS, to: device)
            bounds = DeviceControlBounds.from(device: device)
            activeHorizontalFOV = chosenPair.format.videoFieldOfView
        } catch {
            throw CameraEngineError.lockFailed(error)
        }

        // 5. Connection stabilization (strictly OFF in Open Gate 4:3; optional in 16:9) + iOS 17 rotation angle
        let resolvedNativeStab: NativeISPStabilizationMode
        if let videoConnection = videoDataOutput.connection(with: .video) {
            if chosenPair.option.isOpenGate4by3 {
                videoConnection.preferredVideoStabilizationMode = .off
                resolvedNativeStab = .off
            } else if chosenPair.option.supportedNativeStabilizations.contains(nativeStabilization) {
                videoConnection.preferredVideoStabilizationMode = nativeStabilization.avMode
                resolvedNativeStab = nativeStabilization
            } else {
                videoConnection.preferredVideoStabilizationMode = .off
                resolvedNativeStab = .off
            }

            if videoConnection.isVideoRotationAngleSupported(currentRotationAngle) {
                videoConnection.videoRotationAngle = currentRotationAngle
            }
            if videoConnection.isCameraIntrinsicMatrixDeliverySupported {
                videoConnection.isCameraIntrinsicMatrixDeliveryEnabled = true
            }
        } else {
            resolvedNativeStab = .off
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
            activeNativeStabilization: resolvedNativeStab,
            supportedNativeStabilizations: chosenPair.option.supportedNativeStabilizations,
            isOpenGate4by3: chosenPair.option.isOpenGate4by3,
            bounds: bounds
        )
    }

    private func applyRotationAngleToVideoConnection(_ angle: CGFloat) {
        guard let connection = videoDataOutput.connection(with: .video) else { return }
        if connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
    }

    private static func extractIntrinsicMatrix(from sampleBuffer: CMSampleBuffer) -> simd_float3x3? {
        guard let attachment = CMGetAttachment(
            sampleBuffer,
            key: kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix,
            attachmentModeOut: nil
        ) as? Data,
        attachment.count >= MemoryLayout<matrix_float3x3>.size else {
            return nil
        }
        return attachment.withUnsafeBytes { ptr in
            ptr.load(as: matrix_float3x3.self)
        }
    }
}

// MARK: - Sample Buffer Delegates

extension CameraEngine: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        if output === videoDataOutput {
            autoreleasepool {
                let intrinsics = Self.extractIntrinsicMatrix(from: sampleBuffer)
                onVideoSampleBuffer?(sampleBuffer, activeHorizontalFOV, intrinsics)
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
        let wb = ManualControls.kelvinAndTint(from: device)
        let telemetry = CameraTelemetry(
            iso: device.iso,
            shutterSeconds: CMTimeGetSeconds(device.exposureDuration),
            wbKelvin: wb.kelvin,
            wbTint: wb.tint,
            focusPosition: device.lensPosition,
            measuredFPS: measuredFPS
        )
        onTelemetryUpdate?(telemetry)
    }
}
