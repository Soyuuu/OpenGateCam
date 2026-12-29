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
    let supportsTorch: Bool
    let bounds: DeviceControlBounds
}

// MARK: - Live Telemetry Packet

struct CameraTelemetry: Sendable {
    let iso: Float
    let shutterSeconds: Double
    let exposureTargetOffsetEV: Float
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
    private var currentInterfaceOrientation: UIInterfaceOrientation = .landscapeRight
    private var currentLensIsFront: Bool = false
    private var currentBaseFPS: Double = 24.0
    private var currentManualParams = ManualControlParameters()
    private var currentTorchLevel: Float = 0.0
    private var currentMinimalISPProcessing: Bool = true
    private var currentLensDistortionCorrection: Bool = true
    private var activeHorizontalFOV: Float = 66.0

    private var lastTelemetryTime: CFTimeInterval = 0
    private var lastAutoISOTickTime: CFTimeInterval = 0
    private var isExposureFrozenForRecord: Bool = false
    private var frameCounterWindowStart: CFTimeInterval = 0
    private var framesInWindow: Int = 0

    var onVideoSampleBuffer: ((CMSampleBuffer, Double, Float, simd_float3x3?, Bool) -> Void)?
    var onAudioSampleBuffer: ((CMSampleBuffer) -> Void)?
    var onDroppedFrame: (() -> Void)?
    var onTelemetryUpdate: ((CameraTelemetry) -> Void)?

    override init() {
        super.init()
        session.automaticallyConfiguresApplicationAudioSession = false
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
        minimalISPProcessing: Bool,
        lensDistortionCorrection: Bool,
        interfaceOrientation: UIInterfaceOrientation,
        completion: @escaping (Result<CameraConfigurationSnapshot, Error>) -> Void
    ) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.currentInterfaceOrientation = interfaceOrientation
            self.currentManualParams = manualParams
            self.currentBaseFPS = targetFPS
            self.currentMinimalISPProcessing = minimalISPProcessing
            self.currentLensDistortionCorrection = lensDistortionCorrection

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
                DispatchQueue.main.async { completion(.success(snapshot)) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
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
        minimalISPProcessing: Bool,
        lensDistortionCorrection: Bool,
        interfaceOrientation: UIInterfaceOrientation,
        completion: @escaping (Result<CameraConfigurationSnapshot, Error>) -> Void
    ) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.currentInterfaceOrientation = interfaceOrientation
            self.currentManualParams = manualParams
            self.currentBaseFPS = targetFPS
            self.currentMinimalISPProcessing = minimalISPProcessing
            self.currentLensDistortionCorrection = lensDistortionCorrection

            do {
                let snapshot = try self.applyConfigurationLocked(
                    lens: lens,
                    mode: mode,
                    targetFPS: targetFPS,
                    unlockedFormatID: unlockedFormatID,
                    nativeStabilization: nativeStabilization,
                    manualParams: manualParams
                )
                DispatchQueue.main.async { completion(.success(snapshot)) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    // MARK: - Dedicated Fast-Path Live Control Setters (No Cross-Interference)

    func applyExposureOnly(_ params: ManualControlParameters, baseFPS: Double) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentVideoDevice else { return }
            self.currentManualParams = params
            self.currentBaseFPS = baseFPS
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                ManualControls.applyExposureAndFPS(params, baseFPS: baseFPS, to: device)
            } catch {}
        }
    }

    func applyWhiteBalanceOnly(_ params: ManualControlParameters) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentVideoDevice else { return }
            self.currentManualParams = params
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                ManualControls.applyWhiteBalance(params, to: device)
            } catch {}
        }
    }

    func applyFocusOnly(_ params: ManualControlParameters) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentVideoDevice else { return }
            self.currentManualParams = params
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                ManualControls.applyFocus(params, to: device)
            } catch {}
        }
    }

    func applyAllManualControls(_ params: ManualControlParameters, baseFPS: Double) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentVideoDevice else { return }
            self.currentManualParams = params
            self.currentBaseFPS = baseFPS
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                _ = ManualControls.applyAll(params, baseFPS: baseFPS, to: device)
            } catch {}
        }
    }

    /// Sets continuous LED flash/torch intensity (`0.0` = Off, `0.01...1.0` = 1%–100%).
    func setTorchLevel(_ level: Float) {
        let clamped = min(max(level, 0.0), 1.0)
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.currentTorchLevel = clamped
            guard let device = self.currentVideoDevice, device.hasTorch else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                Self.applyTorchLevelLocked(clamped, to: device)
            } catch {}
        }
    }

    /// Live toggle for Minimal ISP Processing (disables Video HDR, Global Tone Mapping,
    /// & Auto Low-Light Boost to stay as close to raw sensor as iOS permits).
    func setMinimalISPProcessing(_ enabled: Bool) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.currentMinimalISPProcessing = enabled
            guard let device = self.currentVideoDevice else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                Self.applyISPProcessingLocked(
                    minimal: enabled,
                    lensDistortionCorrection: self.currentLensDistortionCorrection,
                    to: device
                )
            } catch {}
        }
    }

    /// Independent toggle for Apple's hardware Geometric Distortion Correction (13mm/26mm rectilinear).
    /// Keeping this ON removes barrel distortion so Gyroflow rotation stabilization is razor-accurate edge-to-edge!
    func setLensDistortionCorrection(_ enabled: Bool) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.currentLensDistortionCorrection = enabled
            guard let device = self.currentVideoDevice else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                Self.applyISPProcessingLocked(
                    minimal: self.currentMinimalISPProcessing,
                    lensDistortionCorrection: enabled,
                    to: device
                )
            } catch {}
        }
    }

    private static func applyISPProcessingLocked(
        minimal: Bool,
        lensDistortionCorrection: Bool,
        to device: AVCaptureDevice
    ) {
        device.automaticallyAdjustsVideoHDREnabled = false
        if device.activeFormat.isVideoHDRSupported {
            device.isVideoHDREnabled = false
        }
        if device.activeFormat.isGlobalToneMappingSupported {
            device.isGlobalToneMappingEnabled = !minimal
        }
        if device.isGeometricDistortionCorrectionSupported {
            device.isGeometricDistortionCorrectionEnabled = lensDistortionCorrection
        }
        if device.isLowLightBoostSupported {
            device.automaticallyEnablesLowLightBoostWhenAvailable = !minimal
        }
        device.isSubjectAreaChangeMonitoringEnabled = !minimal
    }

    private static func applyTorchLevelLocked(_ level: Float, to device: AVCaptureDevice) {
        guard device.hasTorch else { return }
        if level <= 0.005 {
            if device.isTorchModeSupported(.off) {
                device.torchMode = .off
            }
        } else if device.isTorchAvailable && device.isTorchModeSupported(.on) {
            let safeLevel = min(max(level, 0.01), 1.0)
            try? device.setTorchModeOn(level: safeLevel)
        }
    }

    /// Instantly locks White Balance at the current live hardware gains (for AWB Auto-Lock on Record).
    func lockWhiteBalanceAtCurrentGains() {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentVideoDevice else { return }
            guard device.isWhiteBalanceModeSupported(.locked) else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                let raw = device.deviceWhiteBalanceGains
                let maxGain = max(1.0, device.maxWhiteBalanceGain - 0.001)
                let clamped = AVCaptureDevice.WhiteBalanceGains(
                    redGain: min(max(raw.redGain, 1.0), maxGain),
                    greenGain: min(max(raw.greenGain, 1.0), maxGain),
                    blueGain: min(max(raw.blueGain, 1.0), maxGain)
                )
                device.setWhiteBalanceModeLocked(with: clamped, completionHandler: nil)
            } catch {}
        }
    }

    func restoreAutoWhiteBalance() {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentVideoDevice else { return }
            guard device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                device.whiteBalanceMode = .continuousAutoWhiteBalance
            } catch {}
        }
    }

    /// Instantly locks Exposure (ISO + Shutter) at current live values (for Auto ISO Lock on Record).
    func lockExposureAtCurrentValues() {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentVideoDevice else { return }
            self.isExposureFrozenForRecord = true
            guard device.isExposureModeSupported(.custom) else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                let format = device.activeFormat
                let clampedISO = min(max(device.iso, format.minISO), format.maxISO)
                let curDur = device.exposureDuration
                let minDur = format.minExposureDuration
                let maxDur = format.maxExposureDuration
                var clampedDur = curDur
                if CMTimeCompare(clampedDur, minDur) < 0 { clampedDur = minDur }
                if CMTimeCompare(clampedDur, maxDur) > 0 { clampedDur = maxDur }
                device.setExposureModeCustom(duration: clampedDur, iso: clampedISO, completionHandler: nil)
            } catch {}
        }
    }

    func restoreAutoExposure(biasEV: Float) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentVideoDevice else { return }
            self.isExposureFrozenForRecord = false
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                if self.currentManualParams.isShutterPriorityAutoISO {
                    // Stay in Shutter-Priority Auto ISO (locked shutter + live closed-loop Auto ISO resumes)
                    ManualControls.applyExposureAndFPS(self.currentManualParams, baseFPS: self.currentBaseFPS, to: device)
                } else if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                    let clampedBias = min(max(biasEV, device.minExposureTargetBias), device.maxExposureTargetBias)
                    device.setExposureTargetBias(clampedBias, completionHandler: nil)
                }
            } catch {}
        }
    }

    /// Tap-to-focus / subject-tracking point of interest in upright video normalized coords (`0..1`, top-left origin).
    /// Respects Focus Range, Smooth Cinema AF, and Landscape Left (`180°`) vs Landscape Right (`0°`).
    func setPointOfInterest(
        _ uprightNormalizedPoint: CGPoint,
        isContinuousTracking: Bool = false,
        updateExposure: Bool = true
    ) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentVideoDevice else { return }
            let angle = Self.rotationAngle(for: self.currentInterfaceOrientation, isFront: self.currentLensIsFront)
            let sensorPoint: CGPoint
            if abs(angle - 180.0) < 1.0 {
                sensorPoint = CGPoint(x: 1.0 - uprightNormalizedPoint.x, y: 1.0 - uprightNormalizedPoint.y)
            } else {
                sensorPoint = uprightNormalizedPoint
            }
            let clamped = CGPoint(
                x: min(max(sensorPoint.x, 0.0), 1.0),
                y: min(max(sensorPoint.y, 0.0), 1.0)
            )

            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }

                if device.isAutoFocusRangeRestrictionSupported {
                    device.autoFocusRangeRestriction = self.currentManualParams.focusRange.avRestriction
                }
                if device.isSmoothAutoFocusSupported {
                    device.isSmoothAutoFocusEnabled = self.currentManualParams.smoothAutoFocus
                }

                if device.isFocusPointOfInterestSupported && !self.currentManualParams.isFocusManual {
                    device.focusPointOfInterest = clamped
                    // Always prefer `.continuousAutoFocus` during tracking so the lens smoothly tracks
                    // without locking/unlocking or hunting; use `.autoFocus` only on deliberate static tap if needed.
                    let mode: AVCaptureDevice.FocusMode = isContinuousTracking ? .continuousAutoFocus : .continuousAutoFocus
                    if device.isFocusModeSupported(mode) {
                        device.focusMode = mode
                    } else if device.isFocusModeSupported(.autoFocus) {
                        device.focusMode = .autoFocus
                    }
                }
                if updateExposure && device.isExposurePointOfInterestSupported && !self.currentManualParams.isExposureManual {
                    device.exposurePointOfInterest = clamped
                    if device.isExposureModeSupported(.continuousAutoExposure) {
                        device.exposureMode = .continuousAutoExposure
                    }
                }
            } catch {}
        }
    }

    func resetFocusAndExposureToCenter() {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentVideoDevice else { return }
            let center = CGPoint(x: 0.5, y: 0.5)
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                if device.isFocusPointOfInterestSupported && !self.currentManualParams.isFocusManual {
                    device.focusPointOfInterest = center
                    if device.isFocusModeSupported(.continuousAutoFocus) {
                        device.focusMode = .continuousAutoFocus
                    }
                }
                if device.isExposurePointOfInterestSupported && !self.currentManualParams.isExposureManual {
                    device.exposurePointOfInterest = center
                    if device.isExposureModeSupported(.continuousAutoExposure) {
                        device.exposureMode = .continuousAutoExposure
                    }
                }
            } catch {}
        }
    }

    func stopSession(completion: (() -> Void)? = nil) {
        sessionQueue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion?() }
                return
            }
            if self.session.isRunning {
                self.session.stopRunning()
            }
            DispatchQueue.main.async { completion?() }
        }
    }

    func resumeSessionIfConfigured() {
        sessionQueue.async { [weak self] in
            guard let self, self.isConfigured, !self.session.isRunning else { return }
            self.session.startRunning()
        }
    }

    /// Re-attaches the audio input so `AVCaptureAudioDataOutput` picks up newly negotiated 2-channel Stereo format!
    func refreshAudioInputConnection() {
        sessionQueue.async { [weak self] in
            guard let self, self.isConfigured else { return }
            self.session.beginConfiguration()
            defer { self.session.commitConfiguration() }

            if let existing = self.currentAudioInput {
                self.session.removeInput(existing)
                self.currentAudioInput = nil
            }
            if let audioDevice = AVCaptureDevice.default(for: .audio),
               let newInput = try? AVCaptureDeviceInput(device: audioDevice),
               self.session.canAddInput(newInput) {
                Self.configureHardwareStereoIfAvailable(on: newInput)
                self.session.addInput(newInput)
                self.currentAudioInput = newInput
            }
        }
    }

    /// Uses iOS 18+ `multichannelAudioMode = .stereo` when available to lock true hardware stereo mic capture.
    private static func configureHardwareStereoIfAvailable(on audioInput: AVCaptureDeviceInput) {
        if #available(iOS 18.0, *) {
            if audioInput.isMultichannelAudioModeSupported(.stereo) {
                audioInput.multichannelAudioMode = .stereo
            }
        }
    }

    func updateInterfaceOrientation(_ orientation: UIInterfaceOrientation) {
        sessionQueue.async { [weak self] in
            guard let self, !self.isRotationLocked else { return }
            self.currentInterfaceOrientation = orientation
            let angle = Self.rotationAngle(for: orientation, isFront: self.currentLensIsFront)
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

    /// Maps landscape UI orientation to iOS 17 `AVCaptureConnection.videoRotationAngle`.
    /// Front camera sensor is mounted 180° opposite to back camera in landscape.
    static func rotationAngle(for orientation: UIInterfaceOrientation, isFront: Bool) -> CGFloat {
        switch orientation {
        case .landscapeLeft:
            return isFront ? 0.0 : 180.0
        case .landscapeRight:
            return isFront ? 180.0 : 0.0
        default:
            return isFront ? 180.0 : 0.0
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
            if let bestOG = FormatCatalog.bestOpenGateFormat(for: device, preferredFPS: targetFPS) {
                chosenPair = bestOG
            } else if let fallback = unlocked.first, fallback.id < device.formats.count {
                chosenPair = (device.formats[fallback.id], fallback)
            } else {
                throw CameraEngineError.formatUnavailable
            }
        case .uhd16x9:
            if let best4K = FormatCatalog.best16x9Format(for: device, targetWidth: 3840, preferredFPS: targetFPS) {
                chosenPair = best4K
            } else if let fallback = unlocked.first, fallback.id < device.formats.count {
                chosenPair = (device.formats[fallback.id], fallback)
            } else {
                throw CameraEngineError.formatUnavailable
            }
        case .fhd16x9:
            if let best1080 = FormatCatalog.best16x9Format(for: device, targetWidth: 1920, preferredFPS: targetFPS) {
                chosenPair = best1080
            } else if let fallback = unlocked.first, fallback.id < device.formats.count {
                chosenPair = (device.formats[fallback.id], fallback)
            } else {
                throw CameraEngineError.formatUnavailable
            }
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

        // 1. Switch physical camera input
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
            currentLensIsFront = lens.isFront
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

        // 3. Audio input & output (iOS 18+ hardware stereo multichannelAudioMode when available)
        if currentAudioInput == nil,
           let audioDevice = AVCaptureDevice.default(for: .audio),
           let audioInput = try? AVCaptureDeviceInput(device: audioDevice),
           session.canAddInput(audioInput) {
            Self.configureHardwareStereoIfAvailable(on: audioInput)
            session.addInput(audioInput)
            currentAudioInput = audioInput
        } else if let existingAudio = currentAudioInput {
            Self.configureHardwareStereoIfAvailable(on: existingAudio)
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
            Self.applyISPProcessingLocked(
                minimal: currentMinimalISPProcessing,
                lensDistortionCorrection: currentLensDistortionCorrection,
                to: device
            )

            if device.activeFormat.supportedColorSpaces.contains(.P3_D65) {
                device.activeColorSpace = .P3_D65
                colorSpaceName = "P3 D65"
            } else {
                device.activeColorSpace = .sRGB
                colorSpaceName = "Rec.709 / sRGB"
            }

            actualFPS = ManualControls.applyAll(manualParams, baseFPS: targetFPS, to: device)
            if device.hasTorch && !lens.isFront {
                Self.applyTorchLevelLocked(currentTorchLevel, to: device)
            } else {
                currentTorchLevel = 0.0
            }
            bounds = DeviceControlBounds.from(device: device)
            activeHorizontalFOV = chosenPair.format.videoFieldOfView
        } catch {
            throw CameraEngineError.lockFailed(error)
        }

        // 5. Connection stabilization + iOS 17 rotation angle (front & back aware)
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

            let angle = Self.rotationAngle(for: currentInterfaceOrientation, isFront: lens.isFront)
            if videoConnection.isVideoRotationAngleSupported(angle) {
                videoConnection.videoRotationAngle = angle
            }
            if videoConnection.isVideoMirroringSupported {
                // Keep recorded frames unmirrored; preview handles optional selfie mirror in Metal
                videoConnection.isVideoMirrored = false
            }
            if videoConnection.isCameraIntrinsicMatrixDeliverySupported {
                videoConnection.isCameraIntrinsicMatrixDeliveryEnabled = true
            }
        } else {
            resolvedNativeStab = .off
        }

        isConfigured = true
        let fpsPresets = FormatCatalog.supportedFPSPresets(
            for: device,
            mode: mode,
            activeFormat: chosenPair.format
        )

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
            supportsTorch: device.hasTorch && !lens.isFront,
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
        return attachment.withUnsafeBytes { $0.load(as: matrix_float3x3.self) }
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
                let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                let baseHostPTS: Double
                if let syncClock = session.synchronizationClock {
                    let converted = CMSyncConvertTime(rawPTS, from: syncClock, to: CMClockGetHostTimeClock())
                    baseHostPTS = CMTimeGetSeconds(converted)
                } else {
                    baseHostPTS = CMTimeGetSeconds(rawPTS)
                }
                // Shift frame timestamp from integration start to exact exposure center (+0.5 * shutter)
                // so Gyroflow .gcsv & Live Gyro-EIS lock to ~0.0 ms at every shutter speed!
                let expSec = currentVideoDevice.map { CMTimeGetSeconds($0.exposureDuration) } ?? 0.0
                let halfExposure = (expSec.isFinite && expSec > 0) ? min(expSec * 0.5, 0.050) : 0.0
                let hostPTSSeconds = baseHostPTS + halfExposure
                let intrinsics = Self.extractIntrinsicMatrix(from: sampleBuffer)
                onVideoSampleBuffer?(sampleBuffer, hostPTSSeconds, activeHorizontalFOV, intrinsics, currentLensIsFront)
                stepShutterPriorityAutoISOIfNeeded()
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

    /// Closed-loop cinema Auto-ISO controller when Shutter is locked (e.g. 180° / 1/50) while ISO stays Auto (`Tv` mode).
    private func stepShutterPriorityAutoISOIfNeeded() {
        let now = CACurrentMediaTime()
        guard now - lastAutoISOTickTime >= 0.08 else { return } // ~12.5 Hz smooth glide
        lastAutoISOTickTime = now

        sessionQueue.async { [weak self] in
            guard let self,
                  !self.isExposureFrozenForRecord,
                  self.currentManualParams.isShutterPriorityAutoISO,
                  let device = self.currentVideoDevice else {
                return
            }

            let targetBias = self.currentManualParams.exposureBiasEV
            let errorEV = device.exposureTargetOffset - targetBias
            guard abs(errorEV) >= 0.08 else { return }

            let format = device.activeFormat
            let currentISO = device.iso
            // Smooth exponential damping (~0.35 per tick) avoids flicker & exposure pumping
            let factor = powf(2.0, -errorEV * 0.35)
            let nextISO = min(max(currentISO * factor, format.minISO), format.maxISO)
            guard abs(nextISO - currentISO) >= max(1.0, currentISO * 0.015) else { return }

            let lockedDuration = device.exposureDuration
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                device.setExposureModeCustom(duration: lockedDuration, iso: nextISO, completionHandler: nil)
            } catch {}
        }
    }

    private func emitThrottledTelemetryIfNeeded() {
        let now = CACurrentMediaTime()
        if frameCounterWindowStart == 0 { frameCounterWindowStart = now }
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
            exposureTargetOffsetEV: device.exposureTargetOffset,
            wbKelvin: wb.kelvin,
            wbTint: wb.tint,
            focusPosition: device.lensPosition,
            measuredFPS: measuredFPS
        )
        onTelemetryUpdate?(telemetry)
    }
}
