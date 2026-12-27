import AVFoundation
import Combine
import CoreMedia
import Foundation
import simd
import SwiftUI
import UIKit

// MARK: - Supporting UI State Enums

enum CameraPermissionState: Equatable {
    case notDetermined
    case authorized
    case denied
}

enum FrameGuideOption: String, CaseIterable, Identifiable, Sendable {
    case off
    case ruleOfThirds
    case scope239
    case widescreen16x9
    case square1x1
    case vertical9x16

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: return "Off"
        case .ruleOfThirds: return "Rule of Thirds (3×3)"
        case .scope239: return "2.39:1 Anamorphic"
        case .widescreen16x9: return "16:9 Widescreen"
        case .square1x1: return "1:1 Square"
        case .vertical9x16: return "9:16 Vertical (Reels/TikTok)"
        }
    }

    var shortLabel: String {
        switch self {
        case .off: return "OFF"
        case .ruleOfThirds: return "3×3"
        case .scope239: return "2.39:1"
        case .widescreen16x9: return "16:9"
        case .square1x1: return "1:1"
        case .vertical9x16: return "9:16"
        }
    }
}

enum ThermalStatusLevel: String {
    case nominal = "COOL"
    case fair = "WARM"
    case serious = "HOT"
    case critical = "CRIT"

    init(thermalState: ProcessInfo.ThermalState) {
        switch thermalState {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        @unknown default: self = .nominal
        }
    }

    var color: Color {
        switch self {
        case .nominal: return .green
        case .fair: return .yellow
        case .serious: return .orange
        case .critical: return .red
        }
    }

    var icon: String {
        switch self {
        case .nominal: return "thermometer.low"
        case .fair: return "thermometer.medium"
        case .serious, .critical: return "thermometer.high"
        }
    }

    var shouldThrottle: Bool {
        self == .serious || self == .critical
    }
}

// MARK: - AppState (Single Source of Truth: UI <-> All Engines)

@MainActor
final class AppState: ObservableObject {
    // Core Subsystems
    let cameraEngine = CameraEngine()
    let gyroEISController = GyroEISController()
    lazy var gcsvLogger = GCSVLogger(eisController: gyroEISController)
    let metalPipeline = MetalPipeline()
    let audioManager = AudioManager()
    let clipStore = ClipStore()
    let videoWriter = VideoWriter()

    // MARK: - Camera, Lenses, Front Cam & Focal Length mm Zoom
    @Published var availableLenses: [CameraLens] = CameraLens.allCases
    @Published var selectedLens: CameraLens = .wide
    @Published var targetFocalLengthMM: Double = 26.0
    @Published var mirrorFrontPreview: Bool = true
    @Published var captureMode: CaptureMode = .openGate3K
    @Published var useAlternateOpenGateSize: Bool = false
    @Published var targetFPS: Double = 24.0
    @Published var supportedFPSPresets: [Double] = [24.0, 25.0, 30.0]
    @Published var unlockedFormats: [CameraFormatOption] = []
    @Published var selectedUnlockedFormatID: Int?
    @Published var deviceBounds: DeviceControlBounds = .fallback

    @Published var activeCaptureDimensions = CMVideoDimensions(width: 4032, height: 3024)
    @Published var activeOutputDimensions = CMVideoDimensions(width: 3072, height: 2304)
    @Published var activeColorSpaceName: String = "P3 D65"
    @Published var activePixelFormatLabel: String = "420v"
    @Published var isOpenGateActive: Bool = true
    @Published var isSessionRunning: Bool = false
    @Published var isConfiguringCamera: Bool = false

    // MARK: - Manual Controls, Unified Slow Shutter & AWB Auto-Lock
    @Published var manualParams = ManualControlParameters()
    @Published var shutterDisplayUnit: ShutterDisplayUnit = .angle
    @Published var isAEAFWBLocked: Bool = false
    @Published var awbAutoLockOnRecord: Bool = true
    @Published var isAWBLockedForRecord: Bool = false

    // MARK: - Stabilization, Embedded CAMM & Gyroflow GCSV
    @Published var gyroEISLevel: GyroEISLevel = .off
    @Published var nativeISPStabilization: NativeISPStabilizationMode = .off
    @Published var supportedNativeStabilizations: [NativeISPStabilizationMode] = [.off]
    @Published var embedCAMMInContainer: Bool = true
    @Published var gcsvMode: GCSVMode = .auto
    @Published var isGCSVRecordingActive: Bool = false
    @Published var isCAMMRecordingActive: Bool = false
    @Published var lensCalibration: GCSVLensCalibration = .default
    @Published var axisConfigRight: AxisSignConfig = .defaultLandscapeRight
    @Published var axisConfigLeft: AxisSignConfig = .defaultLandscapeLeft

    // MARK: - Color Pipeline, Apple Log 2, Gamma Display Assist & 3D LUT
    @Published var colorProfile: ColorProfileOption = .rec709
    @Published var colorMetadata: ColorMetadataTag = .displayP3
    @Published var enableGammaAssist: Bool = true
    @Published var appleLog2CustomSlot: LogProfileConstants?
    @Published var lutMode: LUTApplicationMode = .off
    @Published var savedLUTURLs: [URL] = []
    @Published var activeLUT: LoadedLUT?

    // MARK: - Codec, Container & Bitrate
    @Published var codec: VideoCodecOption = .hevc8Bit
    @Published var container: VideoContainerOption = .mov
    @Published var bitrateMbps: Double = 55.0
    @Published var gopLength: GOPLengthOption = .gop24
    @Published var autoExportToPhotos: Bool = false

    // MARK: - Audio & VU Meter
    @Published var audioInputs: [AudioInputOption] = []
    @Published var activeAudioInputName: String = "iPhone Microphone"
    @Published var audioDataSources: [AudioDataSourceOption] = []
    @Published var selectedAudioDataSourceID: Int?
    @Published var audioGainTrimDB: Float = 0.0
    @Published var audioMeterLevels: AudioMeterLevels = .silence

    // MARK: - Monitoring, Viewfinder Resolution & Thermal Safety
    @Published var viewfinderResolution: ViewfinderResolutionOption = .p720
    @Published var scopeType: ScopeType = .histogram
    @Published var scopeData: ScopeFrameData = .empty
    @Published var enableZebra: Bool = false
    @Published var zebraThresholdPercent: Double = 90.0
    @Published var enablePeaking: Bool = false
    @Published var peakingColor: FocusPeakingColor = .green
    @Published var enableFalseColor: Bool = false
    @Published var frameGuide: FrameGuideOption = .ruleOfThirds
    @Published var recordPriorityThrottle: Bool = true

    // MARK: - Live Recording & Telemetry
    @Published var isRecording: Bool = false
    @Published var recordingDuration: TimeInterval = 0
    @Published var droppedFrameCount: Int = 0
    @Published var nextClipFileName: String = "CLIP_0001.mov"
    @Published var activeRecordingClipName: String?
    @Published var storageSummary: StorageSummary = .placeholder
    @Published var recordedClips: [RecordedClipItem] = []

    @Published var liveISO: Float = 100
    @Published var liveShutterSeconds: Double = 1.0 / 48.0
    @Published var liveWBKelvin: Float = 5000
    @Published var liveWBTint: Float = 0
    @Published var liveFocusPosition: Float = 0.5
    @Published var measuredFPS: Double = 24.0
    @Published var batteryLevel: Float = 1.0
    @Published var thermalLevel: ThermalStatusLevel = .nominal

    // MARK: - Permissions & Banners
    @Published var permissionState: CameraPermissionState = .notDetermined
    @Published var statusBanner: String?
    @Published var warningBanner: String?
    @Published var errorBanner: String?

    // Thread-safe atomic zoom factor read on videoDataQueue
    private let zoomLock = NSLock()
    private var atomicDigitalZoomFactor: Float = 1.0

    private var recordingStartDate: Date?
    private var recordingTimer: Timer?
    private var bannerDismissTask: Task<Void, Never>?
    private var warningDismissTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private var hasBootstrapped = false
    private var lastBackLens: CameraLens = .wide

    var isGCSVReady: Bool {
        gcsvMode.shouldRecord(liveEISActive: gyroEISLevel.isActive)
    }

    var isGammaAssistCurrentlyActive: Bool {
        colorProfile.usesSoftwareLog && enableGammaAssist && (lutMode == .off || activeLUT == nil)
    }

    var isSlowShutterCurrentlyActive: Bool {
        manualParams.isSlowShutterActive(baseFPS: targetFPS)
    }

    var effectiveFocalLengthLabel: String {
        "\(Int(targetFocalLengthMM.rounded()))mm"
    }

    var currentDigitalZoomFactor: Double {
        max(1.0, targetFocalLengthMM / selectedLens.nativeFocalLengthMM)
    }

    init() {
        self.availableLenses = CameraEngine.discoverAvailableLenses()
        if !availableLenses.contains(selectedLens), let first = availableLenses.first {
            selectedLens = first
        }
        self.targetFocalLengthMM = selectedLens.nativeFocalLengthMM
        self.lensCalibration = GCSVLogger.calibration(for: selectedLens)
        self.axisConfigRight = gyroEISController.axisConfig(forLandscapeLeft: false)
        self.axisConfigLeft = gyroEISController.axisConfig(forLandscapeLeft: true)
        self.appleLog2CustomSlot = LogProfiles.loadAppleLog2Slot()
        self.savedLUTURLs = LUTParser.listSavedLUTURLs()

        wireSubsystems()
        observeDeviceMonitors()
        syncPipelineRenderConfig()
        refreshClipAndStorageInfo()
    }

    // MARK: - Subsystem Wiring

    private func wireSubsystems() {
        let pipeline = self.metalPipeline
        let writer = self.videoWriter
        let eis = self.gyroEISController
        let gcsv = self.gcsvLogger
        let audio = self.audioManager

        // Forward 100 Hz IMU samples to both GCSVLogger and embedded CAMM track
        eis.onNewMotionSample = { sample in
            gcsv.appendMotionSample(sample)
            if writer.isEmbeddingCAMM {
                writer.appendCAMMMotionSample(sample)
            }
        }

        writer.onFirstVideoFramePTS = { ptsSeconds in
            gcsv.markFirstVideoFrame(ptsSeconds: ptsSeconds)
        }

        cameraEngine.onVideoSampleBuffer = { [weak self] sampleBuffer, fov, intrinsics, isFront in
            guard let self, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let ptsSec = CMTimeGetSeconds(pts)
            let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
            let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)

            let (homography, eisScale) = eis.homographyForFrame(
                ptsSeconds: ptsSec,
                frameWidth: width,
                frameHeight: height,
                horizontalFOVDegrees: fov,
                intrinsicMatrix: intrinsics,
                isFrontCamera: isFront
            )

            self.zoomLock.lock()
            let zoomFactor = self.atomicDigitalZoomFactor
            self.zoomLock.unlock()

            pipeline.updatePreviewFrame(
                pixelBuffer: pixelBuffer,
                homography: homography,
                eisScale: eisScale,
                zoomScale: zoomFactor
            )

            if writer.isRecording {
                let appended = writer.appendVideo(
                    sourcePixelBuffer: pixelBuffer,
                    presentationTime: pts,
                    homography: homography,
                    eisScale: eisScale,
                    zoomScale: zoomFactor,
                    pipeline: pipeline
                )
                if !appended {
                    Task { @MainActor [weak self] in
                        self?.droppedFrameCount += 1
                    }
                }
            }
        }

        cameraEngine.onAudioSampleBuffer = { sampleBuffer in
            audio.processAudioSampleBuffer(sampleBuffer)
            if writer.isRecording {
                writer.appendAudio(sampleBuffer: sampleBuffer)
            }
        }

        cameraEngine.onDroppedFrame = { [weak self] in
            if writer.isRecording {
                Task { @MainActor [weak self] in
                    self?.droppedFrameCount += 1
                }
            }
        }

        cameraEngine.onTelemetryUpdate = { [weak self] telemetry in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.liveISO = telemetry.iso
                self.liveShutterSeconds = telemetry.shutterSeconds
                self.liveWBKelvin = telemetry.wbKelvin
                self.liveWBTint = telemetry.wbTint
                self.liveFocusPosition = telemetry.focusPosition
                self.measuredFPS = telemetry.measuredFPS
            }
        }

        pipeline.scopesEngine.onScopeUpdate = { [weak self] data in
            Task { @MainActor [weak self] in
                self?.scopeData = data
            }
        }

        audio.onMeterUpdate = { [weak self] levels in
            Task { @MainActor [weak self] in
                self?.audioMeterLevels = levels
            }
        }

        audio.onRouteChanged = { [weak self] inputs, activeName, dataSources, selectedDS, hotPlugWarn in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.audioInputs = inputs
                self.activeAudioInputName = activeName
                self.audioDataSources = dataSources
                self.selectedAudioDataSourceID = selectedDS
                if let warn = hotPlugWarn {
                    self.showTemporaryWarning(warn)
                }
            }
        }
    }

    private func observeDeviceMonitors() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        updateBatteryAndThermal()

        NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateBatteryAndThermal() }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIDevice.batteryLevelDidChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateBatteryAndThermal() }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let orient = self.currentInterfaceOrientation()
                self.cameraEngine.updateInterfaceOrientation(orient)
                self.gyroEISController.setInterfaceOrientation(orient)
            }
            .store(in: &cancellables)
    }

    // MARK: - Lifecycle & Permissions

    func bootstrapIfNeeded() async {
        guard !hasBootstrapped else { return }
        hasBootstrapped = true

        let videoStatus = AVCaptureDevice.authorizationStatus(for: .video)
        let videoGranted: Bool
        switch videoStatus {
        case .authorized: videoGranted = true
        case .notDetermined: videoGranted = await AVCaptureDevice.requestAccess(for: .video)
        default: videoGranted = false
        }

        guard videoGranted else {
            permissionState = .denied
            return
        }

        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        }

        permissionState = .authorized
        audioManager.configureSession(sampleRate: 48_000)
        gyroEISController.setInterfaceOrientation(currentInterfaceOrientation())
        gyroEISController.startUpdates()
        startCameraSession()
    }

    func handleScenePhaseChange(_ phase: ScenePhase) {
        switch phase {
        case .active:
            UIApplication.shared.isIdleTimerDisabled = true
            if permissionState == .authorized {
                audioManager.refreshRoutes()
                gyroEISController.startUpdates()
                cameraEngine.resumeSessionIfConfigured()
                let orient = currentInterfaceOrientation()
                cameraEngine.updateInterfaceOrientation(orient)
                gyroEISController.setInterfaceOrientation(orient)
            }
            refreshClipAndStorageInfo()
        case .background:
            if isRecording { stopRecording() }
            cameraEngine.stopSession()
            gyroEISController.stopUpdates()
            UIApplication.shared.isIdleTimerDisabled = false
        default:
            break
        }
    }

    // MARK: - Camera, Lenses & Focal Length mm Zoom

    private func startCameraSession() {
        isConfiguringCamera = true
        errorBanner = nil

        cameraEngine.configureAndStart(
            lens: selectedLens,
            mode: captureMode,
            targetFPS: targetFPS,
            unlockedFormatID: selectedUnlockedFormatID,
            nativeStabilization: nativeISPStabilization,
            manualParams: manualParams,
            interfaceOrientation: currentInterfaceOrientation()
        ) { [weak self] result in
            guard let self else { return }
            self.isConfiguringCamera = false
            switch result {
            case .success(let snapshot):
                self.applySnapshot(snapshot)
                self.isSessionRunning = true
            case .failure(let error):
                self.errorBanner = error.localizedDescription
            }
        }
    }

    private func reconfigureCamera() {
        guard !isRecording else { return }
        isConfiguringCamera = true
        errorBanner = nil

        cameraEngine.reconfigure(
            lens: selectedLens,
            mode: captureMode,
            targetFPS: targetFPS,
            unlockedFormatID: selectedUnlockedFormatID,
            nativeStabilization: nativeISPStabilization,
            manualParams: manualParams,
            interfaceOrientation: currentInterfaceOrientation()
        ) { [weak self] result in
            guard let self else { return }
            self.isConfiguringCamera = false
            switch result {
            case .success(let snapshot):
                self.applySnapshot(snapshot)
            case .failure(let error):
                self.errorBanner = error.localizedDescription
            }
        }
    }

    private func applySnapshot(_ snapshot: CameraConfigurationSnapshot) {
        selectedLens = snapshot.lens
        if !snapshot.lens.isFront {
            lastBackLens = snapshot.lens
        }
        captureMode = snapshot.captureMode
        if !manualParams.isSlowShutterActive(baseFPS: targetFPS) {
            targetFPS = snapshot.actualFPS
        }
        supportedFPSPresets = snapshot.supportedFPSPresets
        unlockedFormats = snapshot.unlockedFormats
        if captureMode == .allUnlocked {
            selectedUnlockedFormatID = snapshot.formatOption.id
        }
        activeCaptureDimensions = snapshot.formatOption.dimensions
        activeOutputDimensions = captureMode.outputDimensions(
            nativeDimensions: snapshot.formatOption.dimensions,
            useAlternateSize: useAlternateOpenGateSize
        )
        activeColorSpaceName = snapshot.colorSpaceName
        activePixelFormatLabel = snapshot.formatOption.pixelFormatName
        nativeISPStabilization = snapshot.activeNativeStabilization
        supportedNativeStabilizations = snapshot.supportedNativeStabilizations
        isOpenGateActive = snapshot.isOpenGate4by3
        deviceBounds = snapshot.bounds

        if !snapshot.bounds.supportsManualFocus && manualParams.isFocusManual {
            manualParams.isFocusManual = false
        }

        // Clamp focal length mm to >= active lens native focal length
        if targetFocalLengthMM < snapshot.lens.nativeFocalLengthMM {
            targetFocalLengthMM = snapshot.lens.nativeFocalLengthMM
        }
        syncDigitalZoomFactor()

        lensCalibration = GCSVLogger.calibration(for: snapshot.lens)
        metalPipeline.resetTemporalHistory()
        syncPipelineRenderConfig()
        refreshClipAndStorageInfo()
    }

    func selectLens(_ lens: CameraLens, preserveFocalLengthMM: Double? = nil) {
        guard !isRecording, availableLenses.contains(lens) else { return }
        if lens == selectedLens {
            if let mm = preserveFocalLengthMM {
                setFocalLengthMM(mm)
            } else {
                setFocalLengthMM(lens.nativeFocalLengthMM)
            }
            return
        }
        selectedLens = lens
        selectedUnlockedFormatID = nil
        targetFocalLengthMM = preserveFocalLengthMM ?? lens.nativeFocalLengthMM
        syncDigitalZoomFactor()
        if !lens.supportsManualFocus {
            manualParams.isFocusManual = false
        }
        reconfigureCamera()
    }

    func toggleFrontBackCamera() {
        guard !isRecording else { return }
        if selectedLens.isFront {
            selectLens(availableLenses.contains(lastBackLens) ? lastBackLens : .wide)
        } else if availableLenses.contains(.front) {
            selectLens(.front)
        }
    }

    /// Selects a focal length preset (13mm / 26mm / 35mm / 50mm / 85mm).
    /// When standby on back camera, auto-switches to the sharpest physical lens + exact GPU mm crop.
    /// While recording, performs smooth zero-interruption digital zoom on the active lens!
    func selectFocalLengthPreset(_ preset: FocalLengthPreset) {
        if isRecording || selectedLens.isFront {
            let clamped = max(selectedLens.nativeFocalLengthMM, min(selectedLens.nativeFocalLengthMM * 4.0, preset.focalMM))
            setFocalLengthMM(clamped)
            return
        }

        let desiredLens = preset.optimalBackLens
        if availableLenses.contains(desiredLens) {
            // For 50mm preset on 52mm telephoto: use clean 52mm optical (1.0x) unless user wants 1x crop
            let resolvedMM = (preset == .mm50 && desiredLens == .telephoto) ? 52.0 : preset.focalMM
            selectLens(desiredLens, preserveFocalLengthMM: resolvedMM)
        } else {
            let clamped = max(selectedLens.nativeFocalLengthMM, preset.focalMM)
            setFocalLengthMM(clamped)
        }
    }

    func setFocalLengthMM(_ mm: Double) {
        let minMM = selectedLens.nativeFocalLengthMM
        let maxMM = minMM * 4.0
        targetFocalLengthMM = min(max(mm, minMM), maxMM)
        syncDigitalZoomFactor()
    }

    private func syncDigitalZoomFactor() {
        let factor = Float(max(1.0, targetFocalLengthMM / selectedLens.nativeFocalLengthMM))
        zoomLock.lock()
        atomicDigitalZoomFactor = factor
        zoomLock.unlock()
        metalPipeline.requestPreviewRedraw()
    }

    func selectCaptureMode(_ mode: CaptureMode) {
        guard !isRecording, mode != captureMode else { return }
        captureMode = mode
        bitrateMbps = mode.defaultBitrateMbps
        if mode.isOpenGatePreset { nativeISPStabilization = .off }
        reconfigureCamera()
    }

    func setAlternateOpenGateSize(_ useAlternate: Bool) {
        guard !isRecording else { return }
        useAlternateOpenGateSize = useAlternate
        activeOutputDimensions = captureMode.outputDimensions(
            nativeDimensions: activeCaptureDimensions,
            useAlternateSize: useAlternateOpenGateSize
        )
    }

    func selectFPS(_ fps: Double) {
        guard !isRecording else { return }
        targetFPS = fps
        if manualParams.lock180ShutterAngle {
            manualParams.shutterSeconds = 1.0 / max(fps * 2.0, 1.0)
        }
        reconfigureCamera()
    }

    func selectUnlockedFormat(_ option: CameraFormatOption) {
        guard !isRecording else { return }
        captureMode = .allUnlocked
        selectedUnlockedFormatID = option.id
        if option.isOpenGate4by3 { nativeISPStabilization = .off }
        if targetFPS > option.maxFPS { targetFPS = min(30.0, floor(option.maxFPS)) }
        reconfigureCamera()
    }

    // MARK: - Fast-Path Live Manual Controls (Separated to Prevent Cross-Stalls)

    func updateExposure(_ update: (inout ManualControlParameters) -> Void) {
        update(&manualParams)
        syncPipelineRenderConfig()
        cameraEngine.applyExposureOnly(manualParams, baseFPS: targetFPS)
    }

    func updateWhiteBalance(_ update: (inout ManualControlParameters) -> Void) {
        update(&manualParams)
        cameraEngine.applyWhiteBalanceOnly(manualParams)
    }

    func updateFocus(_ update: (inout ManualControlParameters) -> Void) {
        update(&manualParams)
        cameraEngine.applyFocusOnly(manualParams)
    }

    func toggleExposureManual() {
        updateExposure { p in
            p.isExposureManual.toggle()
            if p.isExposureManual {
                p.iso = min(max(liveISO, deviceBounds.minISO), deviceBounds.maxISO)
                p.shutterSeconds = p.lock180ShutterAngle
                    ? (1.0 / max(targetFPS * 2.0, 1.0))
                    : max(liveShutterSeconds, deviceBounds.minExposureSeconds)
            }
        }
    }

    func toggleShutter180Lock() {
        updateExposure { p in
            p.lock180ShutterAngle.toggle()
            if p.lock180ShutterAngle {
                p.isExposureManual = true
                p.iso = min(max(liveISO, deviceBounds.minISO), deviceBounds.maxISO)
                p.shutterSeconds = 1.0 / max(targetFPS * 2.0, 1.0)
            }
        }
    }

    func toggleWBManual() {
        updateWhiteBalance { p in
            p.isWBManual.toggle()
            if p.isWBManual {
                p.wbKelvin = min(max(liveWBKelvin, 2000), 10000)
                p.wbTint = min(max(liveWBTint, -150), 150)
            }
        }
    }

    func toggleFocusManual() {
        guard deviceBounds.supportsManualFocus else {
            showTemporaryWarning("Lensa \(selectedLens.label) adalah fixed-focus.")
            return
        }
        updateFocus { p in
            p.isFocusManual.toggle()
            if p.isFocusManual {
                p.focusLensPosition = liveFocusPosition
            }
        }
    }

    func toggleAEAFWBLock() {
        isAEAFWBLocked.toggle()
        manualParams.isExposureManual = isAEAFWBLocked
        manualParams.isWBManual = isAEAFWBLocked
        if deviceBounds.supportsManualFocus {
            manualParams.isFocusManual = isAEAFWBLocked
        }
        if isAEAFWBLocked {
            manualParams.iso = min(max(liveISO, deviceBounds.minISO), deviceBounds.maxISO)
            manualParams.shutterSeconds = max(liveShutterSeconds, deviceBounds.minExposureSeconds)
            manualParams.wbKelvin = min(max(liveWBKelvin, 2000), 10000)
            manualParams.wbTint = min(max(liveWBTint, -150), 150)
            manualParams.focusLensPosition = liveFocusPosition
        }
        syncPipelineRenderConfig()
        cameraEngine.applyAllManualControls(manualParams, baseFPS: targetFPS)
    }

    // MARK: - Stabilization & GCSV

    func setGyroEISLevel(_ level: GyroEISLevel) {
        gyroEISLevel = level
        gyroEISController.setLevel(level)
        if level.isActive && gcsvMode == .alwaysOn {
            showTemporaryWarning("Live Gyro-EIS + .gcsv Always On aktif (hindari double-stab di Gyroflow).")
        }
    }

    func cycleGyroEIS() {
        let all = GyroEISLevel.allCases
        if let idx = all.firstIndex(of: gyroEISLevel) {
            setGyroEISLevel(all[(idx + 1) % all.count])
        }
    }

    func setNativeISPStabilization(_ mode: NativeISPStabilizationMode) {
        guard !isRecording, !isOpenGateActive else { return }
        nativeISPStabilization = mode
        reconfigureCamera()
    }

    func updateLensCalibration(_ update: (inout GCSVLensCalibration) -> Void) {
        update(&lensCalibration)
        GCSVLogger.saveCalibration(lensCalibration, for: selectedLens)
    }

    func updateAxisConfig(isLandscapeLeft: Bool, _ update: (inout AxisSignConfig) -> Void) {
        if isLandscapeLeft {
            update(&axisConfigLeft)
            gyroEISController.updateAxisConfig(axisConfigLeft, forLandscapeLeft: true)
        } else {
            update(&axisConfigRight)
            gyroEISController.updateAxisConfig(axisConfigRight, forLandscapeLeft: false)
        }
    }

    // MARK: - Color, Apple Log 2, Gamma Display Assist & LUT

    func setColorProfile(_ profile: ColorProfileOption) {
        colorProfile = profile
        if profile.usesSoftwareLog && !isRecording {
            codec = .hevc10Bit
            colorMetadata = .ituR2020
        } else if !profile.usesSoftwareLog && !isRecording {
            colorMetadata = activeColorSpaceName == "P3 D65" ? .displayP3 : .rec709Neutral
        }
        syncPipelineRenderConfig()
    }

    func importAppleLog2JSON(from url: URL) {
        do {
            let loaded = try LogProfiles.importConstants(from: url)
            appleLog2CustomSlot = loaded
            colorProfile = .appleLog2Slot
            syncPipelineRenderConfig()
            showTemporaryStatus("Custom Log 2 JSON dimuat: \(loaded.name)")
        } catch {
            errorBanner = "Gagal impor JSON: \(error.localizedDescription)"
        }
    }

    func resetAppleLog2ToBuiltIn() {
        LogProfiles.clearAppleLog2Slot()
        appleLog2CustomSlot = nil
        syncPipelineRenderConfig()
        showTemporaryStatus("Apple Log 2 kembali ke preset resmi bawaan.")
    }

    func importCubeLUT(from url: URL) {
        do {
            let loaded = try LUTParser.importAndLoadCube(from: url, device: metalPipeline.device)
            savedLUTURLs = LUTParser.listSavedLUTURLs()
            activeLUT = loaded
            if lutMode == .off { lutMode = .previewOnly }
            syncPipelineRenderConfig()
            showTemporaryStatus("LUT dimuat: \(loaded.title) (\(loaded.size)³)")
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    func selectSavedLUT(url: URL?) {
        guard let url else {
            activeLUT = nil
            lutMode = .off
            syncPipelineRenderConfig()
            return
        }
        do {
            let loaded = try LUTParser.loadCube(from: url, device: metalPipeline.device)
            activeLUT = loaded
            if lutMode == .off { lutMode = .previewOnly }
            syncPipelineRenderConfig()
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    func deleteSavedLUT(url: URL) {
        if activeLUT?.fileURL == url {
            activeLUT = nil
            lutMode = .off
        }
        LUTParser.deleteSavedLUT(at: url)
        savedLUTURLs = LUTParser.listSavedLUTURLs()
        syncPipelineRenderConfig()
    }

    func toggleLUTQuick() {
        if activeLUT == nil {
            if let first = savedLUTURLs.first {
                selectSavedLUT(url: first)
            } else {
                showTemporaryWarning("Belum ada file .cube — impor dulu di Settings → Color & LUT.")
            }
            return
        }
        lutMode = (lutMode == .off) ? .previewOnly : .off
        syncPipelineRenderConfig()
    }

    // MARK: - Pipeline Sync & Audio

    func syncPipelineRenderConfig() {
        let logConst = LogProfiles.activeConstants(for: colorProfile)
        let blendN = manualParams.effectiveTemporalBlendFrames(baseFPS: targetFPS)

        let effectiveScope: ScopeType = (recordPriorityThrottle && thermalLevel.shouldThrottle && scopeType != .histogram)
            ? .off
            : scopeType
        metalPipeline.scopesEngine.setScopeType(effectiveScope)

        metalPipeline.updateConfig { cfg in
            cfg.colorProfile = colorProfile
            cfg.logConstants = logConst
            cfg.colorMetadata = colorMetadata
            cfg.enableGammaAssist = enableGammaAssist
            cfg.mirrorFrontPreview = mirrorFrontPreview
            cfg.isFrontCamera = selectedLens.isFront
            cfg.lutMode = lutMode
            cfg.activeLUT = activeLUT
            cfg.temporalBlendFrames = blendN
            cfg.enableZebra = enableZebra
            cfg.zebraThreshold = Float(zebraThresholdPercent / 100.0)
            cfg.enablePeaking = enablePeaking
            cfg.peakingColor = peakingColor
            cfg.enableFalseColor = enableFalseColor
        }
    }

    func setContainer(_ newContainer: VideoContainerOption) {
        guard !isRecording else { return }
        container = newContainer
        refreshClipAndStorageInfo()
    }

    func setBitrate(_ mbps: Double) {
        guard !isRecording else { return }
        bitrateMbps = min(max(mbps, 15.0), 150.0)
        refreshClipAndStorageInfo()
    }

    func selectAudioInput(uid: String) { audioManager.selectInput(uid: uid) }
    func selectAudioDataSource(id: Int) { audioManager.selectDataSource(id: id) }
    func setAudioGainTrim(_ db: Float) {
        audioGainTrimDB = db
        audioManager.setGainTrimDB(db)
    }

    // MARK: - Recording Control (AWB Auto-Lock + Embedded CAMM + .gcsv)

    func toggleRecording() {
        if isRecording { stopRecording() } else { startRecording() }
    }

    private func startRecording() {
        guard !isRecording, !isConfiguringCamera, isSessionRunning else { return }

        errorBanner = nil
        let clip = clipStore.allocateNextClip(container: container)
        let outDims = captureMode.outputDimensions(
            nativeDimensions: activeCaptureDimensions,
            useAlternateSize: useAlternateOpenGateSize
        )

        let shouldLogGCSV = gcsvMode.shouldRecord(liveEISActive: gyroEISLevel.isActive)
        let shouldEmbedCAMM = embedCAMMInContainer && !gyroEISLevel.isActive
        let isLandscapeLeft = currentInterfaceOrientation() == .landscapeLeft

        let config = VideoWriterConfiguration(
            clip: clip,
            fileType: container.avFileType,
            width: Int(outDims.width),
            height: Int(outDims.height),
            codec: codec,
            bitrateMbps: bitrateMbps,
            gopLength: gopLength,
            targetFPS: targetFPS,
            colorMetadata: colorMetadata,
            embedCAMMTrack: shouldEmbedCAMM,
            recommendedAudioSettings: cameraEngine.recommendedAudioSettings(for: container.avFileType)
        )

        do {
            cameraEngine.setRotationLocked(true)
            metalPipeline.resetTemporalHistory()

            // AWB Auto-Lock on Record: freeze current WB gains cleanly so color never shifts mid-clip
            if awbAutoLockOnRecord && !manualParams.isWBManual {
                cameraEngine.lockWhiteBalanceAtCurrentGains()
                isAWBLockedForRecord = true
            }

            if shouldLogGCSV {
                gcsvLogger.beginSession(
                    gcsvURL: clip.sidecarGCSVURL,
                    videoFileName: clip.fileName,
                    lens: selectedLens,
                    liveEISActive: gyroEISLevel.isActive,
                    isLandscapeLeft: isLandscapeLeft
                )
            }

            try videoWriter.start(configuration: config)
            isRecording = true
            isGCSVRecordingActive = shouldLogGCSV
            isCAMMRecordingActive = videoWriter.isEmbeddingCAMM
            droppedFrameCount = 0
            recordingDuration = 0
            recordingStartDate = Date()
            activeRecordingClipName = clip.fileName
            startRecordingTimer()
            refreshClipAndStorageInfo()
        } catch {
            cameraEngine.setRotationLocked(false)
            if isAWBLockedForRecord {
                cameraEngine.restoreAutoWhiteBalance()
                isAWBLockedForRecord = false
            }
            if shouldLogGCSV { gcsvLogger.finishSessionWithPostRoll() }
            clipStore.removeEmptyClipIfNeeded(at: clip.videoURL)
            errorBanner = error.localizedDescription
            refreshClipAndStorageInfo()
        }
    }

    private func stopRecording() {
        guard isRecording else { return }

        stopRecordingTimer()
        isRecording = false
        let wasLoggingGCSV = isGCSVRecordingActive
        let wasEmbeddingCAMM = isCAMMRecordingActive
        isGCSVRecordingActive = false
        isCAMMRecordingActive = false
        let shouldExportPhotos = autoExportToPhotos

        if isAWBLockedForRecord {
            cameraEngine.restoreAutoWhiteBalance()
            isAWBLockedForRecord = false
        }

        if wasLoggingGCSV {
            gcsvLogger.finishSessionWithPostRoll { [weak self] in
                self?.refreshMediaLibrary()
            }
        }

        videoWriter.finish { [weak self] result in
            guard let self else { return }
            self.cameraEngine.setRotationLocked(false)
            self.activeRecordingClipName = nil
            self.recordingDuration = 0
            self.refreshClipAndStorageInfo()
            self.refreshMediaLibrary()

            switch result {
            case .success(let clip):
                var tags: [String] = []
                if wasEmbeddingCAMM { tags.append("CAMM") }
                if wasLoggingGCSV { tags.append(".gcsv") }
                let suffix = tags.isEmpty ? "" : " [\(tags.joined(separator: " + "))]"
                self.showTemporaryStatus("Tersimpan: \(clip.fileName)\(suffix)")
                if shouldExportPhotos {
                    Task {
                        let exportResult = await self.clipStore.exportToPhotos(videoURL: clip.videoURL)
                        if case .failure(let err) = exportResult {
                            self.errorBanner = err.localizedDescription
                        }
                    }
                }
            case .failure(let error):
                self.errorBanner = error.localizedDescription
            }
        }
    }

    // MARK: - Media Library

    func refreshMediaLibrary() { recordedClips = clipStore.listRecordedClips() }

    func deleteRecordedClip(_ item: RecordedClipItem) {
        clipStore.deleteClip(item)
        refreshMediaLibrary()
        refreshClipAndStorageInfo()
    }

    func exportClipToPhotos(_ item: RecordedClipItem) {
        Task {
            let res = await clipStore.exportToPhotos(videoURL: item.videoURL)
            switch res {
            case .success: showTemporaryStatus("Diekspor ke Photos")
            case .failure(let err): errorBanner = err.localizedDescription
            }
        }
    }

    // MARK: - Timers & Formatters

    private func startRecordingTimer() {
        recordingTimer?.invalidate()
        recordingTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let start = self.recordingStartDate else { return }
                self.recordingDuration = Date().timeIntervalSince(start)
                self.storageSummary = self.clipStore.storageSummary(bitrateMbps: self.bitrateMbps)
            }
        }
    }

    private func stopRecordingTimer() {
        recordingTimer?.invalidate()
        recordingTimer = nil
        recordingStartDate = nil
    }

    func refreshClipAndStorageInfo() {
        let baseName = clipStore.peekNextClipBaseName()
        nextClipFileName = "\(baseName).\(container.fileExtension)"
        storageSummary = clipStore.storageSummary(bitrateMbps: bitrateMbps)
    }

    private func updateBatteryAndThermal() {
        let rawBattery = UIDevice.current.batteryLevel
        batteryLevel = rawBattery >= 0 ? rawBattery : 1.0
        thermalLevel = ThermalStatusLevel(thermalState: ProcessInfo.processInfo.thermalState)
        syncPipelineRenderConfig()
    }

    func showTemporaryStatus(_ message: String) {
        statusBanner = message
        bannerDismissTask?.cancel()
        bannerDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled else { return }
            self?.statusBanner = nil
        }
    }

    func showTemporaryWarning(_ message: String) {
        warningBanner = message
        warningDismissTask?.cancel()
        warningDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_500_000_000)
            guard !Task.isCancelled else { return }
            self?.warningBanner = nil
        }
    }

    private func currentInterfaceOrientation() -> UIInterfaceOrientation {
        let windowScene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        return windowScene?.interfaceOrientation ?? .landscapeRight
    }

    var formattedTimecode: String {
        let total = max(0.0, recordingDuration)
        let fps = max(1, Int(targetFPS.rounded()))
        let hours = Int(total) / 3600
        let minutes = (Int(total) % 3600) / 60
        let seconds = Int(total) % 60
        let frames = Int((total - floor(total)) * Double(fps)) % fps
        return String(format: "%02d:%02d:%02d:%02d", hours, minutes, seconds, frames)
    }

    var formattedShutterReadout: String {
        let sec = manualParams.isExposureManual ? manualParams.shutterSeconds : liveShutterSeconds
        guard sec > 0, sec.isFinite else { return "--" }

        // Always show explicit fraction (e.g. 1/4, 1/8) when slow shutter is active
        if manualParams.isSlowShutterActive(baseFPS: targetFPS) {
            let denom = max(1, Int((1.0 / sec).rounded()))
            return "1/\(denom)"
        }

        switch shutterDisplayUnit {
        case .angle:
            let angle = min(360.0, max(1.0, sec * targetFPS * 360.0))
            return "\(Int(angle.rounded()))°"
        case .speed:
            if sec >= 0.5 { return String(format: "%.1fs", sec) }
            let denom = max(1, Int((1.0 / sec).rounded()))
            return "1/\(denom)"
        }
    }

    static func formatStorageDuration(_ duration: TimeInterval) -> String {
        let total = max(0, Int(duration))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        return String(format: "%d:%02d:%02d", hours, minutes, seconds)
    }
}
