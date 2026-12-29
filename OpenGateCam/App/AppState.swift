import AVFoundation
import Combine
import CoreMedia
import Foundation
import Photos
import QuartzCore
import simd
import SwiftUI
import UIKit

// MARK: - Supporting UI State Enums

enum CameraPermissionState: Equatable {
    case notDetermined
    case authorized
    case denied
}

enum FrameGuideOption: String, CaseIterable, Identifiable, Codable, Sendable {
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

// MARK: - Complete Persisted Settings Snapshot (Never Resets Across App Restarts)

private struct PersistedAppSettings: Codable {
    var selectedLensRaw: String
    var captureModeRaw: String
    var useAlternateOpenGateSize: Bool
    var targetFPS: Double
    var selectedUnlockedFormatID: Int?
    var mirrorFrontPreview: Bool

    var isExposureManual: Bool
    var isShutterManual: Bool?
    var iso: Float
    var shutterSeconds: Double
    var lock180ShutterAngle: Bool
    var exposureBiasEV: Float
    var slowShutterBackendRaw: String
    var isWBManual: Bool
    var wbKelvin: Float
    var wbTint: Float
    var isFocusManual: Bool
    var focusLensPosition: Float
    var focusAreaModeRaw: String?
    var focusRangeRaw: String?
    var smoothAutoFocus: Bool?
    var subjectTrackingEnabled: Bool?
    var showZoomSliderInLensPanel: Bool?

    var shutterDisplayUnitRaw: String
    var isoAutoLockOnRecord: Bool
    var awbAutoLockOnRecord: Bool
    var enableExpandableISO: Bool?
    var minimalISPProcessing: Bool?
    var lensDistortionCorrection: Bool?

    var gyroEISLevelRaw: String
    var nativeISPStabilizationRaw: String
    var gcsvModeRaw: String

    var colorProfileRaw: String
    var colorMetadataRaw: String
    var enableGammaAssist: Bool
    var embedLUTModeRaw: String?
    var lutModeRaw: String
    var activeLUTFileName: String?

    var codecRaw: String
    var containerRaw: String
    var bitrateMbps: Double
    var gopLengthRaw: Int
    var autoExportToPhotos: Bool
    var syncPhotosNoDuplicate: Bool?

    var audioGainTrimDB: Float
    var preferAllMicsAudio: Bool?
    var micModeRaw: String?

    var viewfinderResolutionRaw: String
    var scopeTypeRaw: String
    var showMonitorScope: Bool?
    var showEVMeter: Bool?
    var enableZebra: Bool
    var zebraThresholdPercent: Double
    var enablePeaking: Bool
    var peakingColorRaw: String
    var enableFalseColor: Bool
    var frameGuideRaw: String
    var recordPriorityThrottle: Bool

    // Batch 1 Pro Cinema Extensions (Optional for backward compatibility)
    var offSpeedConformRaw: String?
    var enableTimecodeTrack: Bool?
    var blackProMistLevelRaw: String?
    var blackProMistBakeToRecord: Bool?
    var audioCodecRaw: String?
    var audioAutoLevel: Bool?
    var audioLowCutRaw: String?
    var enableAudioLimiter: Bool?
    var enableHeadphoneMonitor: Bool?
    var mixBackgroundMusic: Bool?
    var showVirtualHorizon: Bool?
    var enableVolumeButtonRecord: Bool?
    var autoDimOLEDAfterSeconds: Int?
    var rackFocusDuration: Double?
}

// MARK: - AppState (Single Source of Truth: UI <-> All Engines)

@MainActor
final class AppState: ObservableObject {
    private static let persistedSettingsKey = "opengatecam.persistedSettings.v1"

    // Core Subsystems
    let cameraEngine = CameraEngine()
    let subjectTracker = SubjectTracker()
    let gyroEISController = GyroEISController()
    lazy var gcsvLogger = GCSVLogger(eisController: gyroEISController)
    let metalPipeline = MetalPipeline()
    let audioManager = AudioManager()
    let clipStore = ClipStore()
    let videoWriter = VideoWriter()
    let externalMonitorManager = ExternalMonitorManager()

    // MARK: - Camera, Lenses, Front Cam & Focal Length mm Zoom
    @Published var availableLenses: [CameraLens] = CameraLens.allCases
    @Published var selectedLens: CameraLens = .wide
    @Published var targetFocalLengthMM: Double = 26.0
    @Published var showZoomSliderInLensPanel: Bool = false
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

    // MARK: - Manual Controls, Unified Slow Shutter & Auto-Lock on Record
    @Published var manualParams = ManualControlParameters()
    @Published var shutterDisplayUnit: ShutterDisplayUnit = .angle
    @Published var isAEAFWBLocked: Bool = false
    @Published var isoAutoLockOnRecord: Bool = true
    @Published var isExposureLockedForRecord: Bool = false
    @Published var awbAutoLockOnRecord: Bool = true
    @Published var isAWBLockedForRecord: Bool = false
    @Published var enableExpandableISO: Bool = false
    @Published var minimalISPProcessing: Bool = true
    @Published var lensDistortionCorrection: Bool = true

    // MARK: - Stabilization & Gyroflow GCSV
    @Published var gyroEISLevel: GyroEISLevel = .off
    @Published var nativeISPStabilization: NativeISPStabilizationMode = .off
    @Published var supportedNativeStabilizations: [NativeISPStabilizationMode] = [.off]
    @Published var gcsvMode: GCSVMode = .auto
    @Published var isGCSVRecordingActive: Bool = false
    @Published var lensCalibration: GCSVLensCalibration = .default
    @Published var axisConfigRight: AxisSignConfig = .defaultLandscapeRight
    @Published var axisConfigLeft: AxisSignConfig = .defaultLandscapeLeft

    // MARK: - Color Pipeline, Apple Log 2, Gamma Display Assist, Embed LUT & 3D LUT
    @Published var colorProfile: ColorProfileOption = .rec709
    @Published var colorMetadata: ColorMetadataTag = .displayP3
    @Published var enableGammaAssist: Bool = true
    @Published var embedLUTMode: EmbedLUTMode = .editableMetaLUTOnly
    @Published var blackProMistLevel: BlackProMistLevel = .off
    @Published var blackProMistBakeToRecord: Bool = false
    @Published var appleLog2CustomSlot: LogProfileConstants?
    @Published var lutMode: LUTApplicationMode = .off
    @Published var savedLUTURLs: [URL] = []
    @Published var activeLUT: LoadedLUT?

    // MARK: - Continuous LED Flash / Torch (0–100%)
    @Published var torchLevel: Double = 0.0
    @Published var supportsTorch: Bool = true
    private var lastNonZeroTorchLevel: Double = 0.5
    private var pendingCubeTextForRecording: String?

    // MARK: - Codec, Container, Off-Speed Slow-Mo & Timecode
    @Published var codec: VideoCodecOption = .hevc8Bit
    @Published var container: VideoContainerOption = .mov
    @Published var bitrateMbps: Double = 55.0
    @Published var gopLength: GOPLengthOption = .gop24
    @Published var offSpeedConform: OffSpeedConformOption = .off
    @Published var enableTimecodeTrack: Bool = true
    @Published var autoExportToPhotos: Bool = false
    @Published var syncPhotosNoDuplicate: Bool = false
    @Published var activeStorageFolderName: String = "OpenGateCam/Clips (Default)"
    @Published var isUsingCustomFolder: Bool = false

    // MARK: - Audio Pro & Compact VU Meter
    @Published var micMode: MicModeOption = .auto
    @Published var externalAudioInputName: String?
    @Published var audioCodec: AudioCodecOption = .aac
    @Published var audioAutoLevel: Bool = true
    @Published var audioLowCut: AudioLowCutOption = .off
    @Published var enableAudioLimiter: Bool = true
    @Published var enableHeadphoneMonitor: Bool = false
    @Published var mixBackgroundMusic: Bool = false
    @Published var isHeadphoneOutputConnected: Bool = false
    @Published var activeAudioOutputName: String = "Speaker"
    @Published var audioInputs: [AudioInputOption] = []
    @Published var activeAudioInputName: String = "iPhone Microphone"
    @Published var compactAudioInputName: String = "iPhone Mic"
    @Published var audioDataSources: [AudioDataSourceOption] = []
    @Published var selectedAudioDataSourceID: Int?
    @Published var isAllMicsAudioMode: Bool = false
    @Published var supportedPolarPatterns: [String] = []
    @Published var selectedPolarPattern: String?
    @Published var audioGainTrimDB: Float = 0.0
    @Published var audioMeterLevels: AudioMeterLevels = .silence

    // MARK: - Monitoring, Virtual Horizon, OLED Dimmer, Volume Record & Presets
    @Published var viewfinderResolution: ViewfinderResolutionOption = .p720
    @Published var showMonitorScope: Bool = true
    @Published var showEVMeter: Bool = true
    @Published var showVirtualHorizon: Bool = false
    @Published var horizonRollDegrees: Float = 0.0
    @Published var horizonPitchDegrees: Float = 0.0
    @Published var enableVolumeButtonRecord: Bool = true
    @Published var autoDimOLEDAfterSeconds: Int = 0
    @Published var isOLEDDimmed: Bool = false
    @Published var savedPresetSlots: Set<Int> = []

    // MARK: - Rack Focus A <-> B (Cubic-Bezier Smooth Transition)
    @Published var rackFocusPointA: Float?
    @Published var rackFocusPointB: Float?
    @Published var rackFocusDuration: Double = 1.5
    @Published var isRackFocusRunning: Bool = false
    @Published var rackFocusAtB: Bool = false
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
    @Published var isRecordingPaused: Bool = false
    @Published var recordingDuration: TimeInterval = 0
    @Published var droppedFrameCount: Int = 0
    @Published var nextClipFileName: String = "CLIP_0001.mov"
    @Published var activeRecordingClipName: String?
    @Published var storageSummary: StorageSummary = .placeholder
    @Published var recordedClips: [RecordedClipItem] = []

    @Published var liveISO: Float = 100
    @Published var liveShutterSeconds: Double = 1.0 / 48.0
    @Published var liveExposureOffsetEV: Float = 0.0
    @Published var liveWBKelvin: Float = 5000
    @Published var liveWBTint: Float = 0
    @Published var liveFocusPosition: Float = 0.5
    @Published var measuredFPS: Double = 24.0
    @Published var batteryLevel: Float = 1.0
    @Published var thermalLevel: ThermalStatusLevel = .nominal

    // MARK: - Permissions, Focus Reticles, Subject Tracking & Banners
    @Published var permissionState: CameraPermissionState = .notDetermined
    @Published var subjectTrackingEnabled: Bool = true
    @Published var subjectTrackingState: SubjectTrackingState?
    @Published var tapFocusIndicatorUV: CGPoint?
    @Published var wbPopupMessage: String?
    @Published var statusBanner: String?
    @Published var warningBanner: String?
    @Published var errorBanner: String?

    private let zoomLock = NSLock()
    private var atomicDigitalZoomFactor: Float = 1.0
    private let opticalLock = NSLock()
    private var latestIntrinsicMatrix: simd_float3x3?
    private var latestHorizontalFOVDegrees: Float = 66.0

    // Cubic-Bezier Smooth Digital Zoom Animator State
    private var zoomDisplayLink: CADisplayLink?
    private var zoomDisplayLinkProxy: ZoomDisplayLinkProxy?
    private var zoomAnimStartTime: CFTimeInterval = 0
    private var zoomAnimDuration: CFTimeInterval = 0.34
    private var zoomAnimFromMM: Double = 26.0
    private var zoomAnimToMM: Double = 26.0
    private var lastTrackingFocusUpdateTime: CFTimeInterval = 0
    private var lastAppliedFocusPoint: CGPoint = CGPoint(x: 0.5, y: 0.5)

    private var recordingStartDate: Date?
    private var accumulatedRecordedSeconds: TimeInterval = 0
    private var recordingTimer: Timer?
    private var rackDisplayLink: CADisplayLink?
    private var rackDisplayLinkProxy: ZoomDisplayLinkProxy?
    private var rackAnimStartTime: CFTimeInterval = 0
    private var rackAnimFromPos: Float = 0.5
    private var rackAnimToPos: Float = 0.5
    private var bannerDismissTask: Task<Void, Never>?
    private var warningDismissTask: Task<Void, Never>?
    private var wbPopupDismissTask: Task<Void, Never>?
    private var tapIndicatorDismissTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private var hasBootstrapped = false
    private var isRestoringSettings = false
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

    var isDigitalZoomActive: Bool {
        currentDigitalZoomFactor > 1.02
    }

    var effectiveMaxISO: Float {
        enableExpandableISO ? max(deviceBounds.maxISO, 25_600.0) : deviceBounds.maxISO
    }

    var activeISODigitalGain: Float {
        guard manualParams.isExposureManual,
              enableExpandableISO,
              manualParams.iso > deviceBounds.maxISO + 0.5 else {
            return 1.0
        }
        let hwMax = max(deviceBounds.maxISO, 1.0)
        return min(max(manualParams.iso / hwMax, 1.0), 16.0)
    }

    var isExpandableISOActive: Bool {
        activeISODigitalGain > 1.005
    }

    var expandableISOBoostEV: Float {
        isExpandableISOActive ? log2f(activeISODigitalGain) : 0.0
    }

    var effectiveOffSpeedConformFPS: Double? {
        guard let targetConform = offSpeedConform.targetPlaybackFPS,
              targetFPS > targetConform + 1.0 else {
            return nil
        }
        return targetConform
    }

    var isOffSpeedSlowMoActive: Bool {
        effectiveOffSpeedConformFPS != nil
    }

    var effectiveFocalLengthLabel: String {
        "\(Int(targetFocalLengthMM.rounded()))mm"
    }

    var currentDigitalZoomFactor: Double {
        max(1.0, targetFocalLengthMM / selectedLens.nativeFocalLengthMM)
    }

    init() {
        self.availableLenses = CameraEngine.discoverAvailableLenses()
        self.savedLUTURLs = LUTParser.listSavedLUTURLs()
        self.appleLog2CustomSlot = LogProfiles.loadAppleLog2Slot()
        self.axisConfigRight = gyroEISController.axisConfig(forLandscapeLeft: false)
        self.axisConfigLeft = gyroEISController.axisConfig(forLandscapeLeft: true)

        restorePersistedSettings()

        if !availableLenses.contains(selectedLens), let first = availableLenses.first {
            selectedLens = first
        }
        self.targetFocalLengthMM = selectedLens.nativeFocalLengthMM
        self.lensCalibration = GCSVLogger.calibration(for: selectedLens)
        self.gyroEISController.setLevel(gyroEISLevel)
        self.audioManager.setAutoLevelEnabled(audioAutoLevel)
        self.audioManager.setGainTrimDB(audioGainTrimDB)
        self.audioManager.setLowCutOption(audioLowCut)
        self.audioManager.setLimiterEnabled(enableAudioLimiter)
        self.audioManager.setMixBackgroundMusicEnabled(mixBackgroundMusic)
        self.refreshSavedPresetSlots()
        self.syncStorageFolderMetadata()

        wireSubsystems()
        observeDeviceMonitors()
        observeAutoSaveSettings()
        syncPipelineRenderConfig()
        refreshClipAndStorageInfo()
    }

    // MARK: - Complete Settings Persistence (UserDefaults)

    private func observeAutoSaveSettings() {
        objectWillChange
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.savePersistedSettings()
            }
            .store(in: &cancellables)
    }

    func savePersistedSettings() {
        guard !isRestoringSettings else { return }
        let snapshot = makeCurrentSettingsSnapshot()
        if let data = try? JSONEncoder().encode(snapshot) {
            UserDefaults.standard.set(data, forKey: Self.persistedSettingsKey)
        }
    }

    private func makeCurrentSettingsSnapshot() -> PersistedAppSettings {
        PersistedAppSettings(
            selectedLensRaw: selectedLens.rawValue,
            captureModeRaw: captureMode.rawValue,
            useAlternateOpenGateSize: useAlternateOpenGateSize,
            targetFPS: targetFPS,
            selectedUnlockedFormatID: selectedUnlockedFormatID,
            mirrorFrontPreview: mirrorFrontPreview,
            isExposureManual: manualParams.isExposureManual,
            isShutterManual: manualParams.isShutterManual,
            iso: manualParams.iso,
            shutterSeconds: manualParams.shutterSeconds,
            lock180ShutterAngle: manualParams.lock180ShutterAngle,
            exposureBiasEV: manualParams.exposureBiasEV,
            slowShutterBackendRaw: manualParams.slowShutterBackend.rawValue,
            isWBManual: manualParams.isWBManual,
            wbKelvin: manualParams.wbKelvin,
            wbTint: manualParams.wbTint,
            isFocusManual: manualParams.isFocusManual,
            focusLensPosition: manualParams.focusLensPosition,
            focusAreaModeRaw: manualParams.focusAreaMode.rawValue,
            focusRangeRaw: manualParams.focusRange.rawValue,
            smoothAutoFocus: manualParams.smoothAutoFocus,
            subjectTrackingEnabled: subjectTrackingEnabled,
            showZoomSliderInLensPanel: showZoomSliderInLensPanel,
            shutterDisplayUnitRaw: shutterDisplayUnit.rawValue,
            isoAutoLockOnRecord: isoAutoLockOnRecord,
            awbAutoLockOnRecord: awbAutoLockOnRecord,
            enableExpandableISO: enableExpandableISO,
            minimalISPProcessing: minimalISPProcessing,
            lensDistortionCorrection: lensDistortionCorrection,
            gyroEISLevelRaw: gyroEISLevel.rawValue,
            nativeISPStabilizationRaw: nativeISPStabilization.rawValue,
            gcsvModeRaw: gcsvMode.rawValue,
            colorProfileRaw: colorProfile.rawValue,
            colorMetadataRaw: colorMetadata.rawValue,
            enableGammaAssist: enableGammaAssist,
            embedLUTModeRaw: embedLUTMode.rawValue,
            lutModeRaw: lutMode.rawValue,
            activeLUTFileName: activeLUT?.fileURL.lastPathComponent,
            codecRaw: codec.rawValue,
            containerRaw: container.rawValue,
            bitrateMbps: bitrateMbps,
            gopLengthRaw: gopLength.rawValue,
            autoExportToPhotos: autoExportToPhotos,
            syncPhotosNoDuplicate: syncPhotosNoDuplicate,
            audioGainTrimDB: audioGainTrimDB,
            preferAllMicsAudio: micMode == .stereoFull,
            micModeRaw: micMode.rawValue,
            viewfinderResolutionRaw: viewfinderResolution.rawValue,
            scopeTypeRaw: scopeType.rawValue,
            showMonitorScope: showMonitorScope,
            showEVMeter: showEVMeter,
            enableZebra: enableZebra,
            zebraThresholdPercent: zebraThresholdPercent,
            enablePeaking: enablePeaking,
            peakingColorRaw: peakingColor.rawValue,
            enableFalseColor: enableFalseColor,
            frameGuideRaw: frameGuide.rawValue,
            recordPriorityThrottle: recordPriorityThrottle,
            offSpeedConformRaw: offSpeedConform.rawValue,
            enableTimecodeTrack: enableTimecodeTrack,
            blackProMistLevelRaw: blackProMistLevel.rawValue,
            blackProMistBakeToRecord: blackProMistBakeToRecord,
            audioCodecRaw: audioCodec.rawValue,
            audioAutoLevel: audioAutoLevel,
            audioLowCutRaw: audioLowCut.rawValue,
            enableAudioLimiter: enableAudioLimiter,
            enableHeadphoneMonitor: enableHeadphoneMonitor,
            mixBackgroundMusic: mixBackgroundMusic,
            showVirtualHorizon: showVirtualHorizon,
            enableVolumeButtonRecord: enableVolumeButtonRecord,
            autoDimOLEDAfterSeconds: autoDimOLEDAfterSeconds,
            rackFocusDuration: rackFocusDuration
        )
    }

    private func restorePersistedSettings() {
        guard let data = UserDefaults.standard.data(forKey: Self.persistedSettingsKey),
              let saved = try? JSONDecoder().decode(PersistedAppSettings.self, from: data) else {
            return
        }
        applySettingsSnapshot(saved)
    }

    private func applySettingsSnapshot(_ saved: PersistedAppSettings) {
        isRestoringSettings = true
        defer { isRestoringSettings = false }

        if let lens = CameraLens(rawValue: saved.selectedLensRaw) { selectedLens = lens }
        if let mode = CaptureMode(rawValue: saved.captureModeRaw) { captureMode = mode }
        useAlternateOpenGateSize = saved.useAlternateOpenGateSize
        targetFPS = saved.targetFPS
        selectedUnlockedFormatID = saved.selectedUnlockedFormatID
        mirrorFrontPreview = saved.mirrorFrontPreview

        manualParams.isExposureManual = saved.isExposureManual
        if let shMan = saved.isShutterManual { manualParams.isShutterManual = shMan }
        manualParams.iso = saved.iso
        manualParams.shutterSeconds = saved.shutterSeconds
        manualParams.lock180ShutterAngle = saved.lock180ShutterAngle
        manualParams.exposureBiasEV = saved.exposureBiasEV
        if let backend = SlowShutterBackend(rawValue: saved.slowShutterBackendRaw) {
            manualParams.slowShutterBackend = backend
        }
        manualParams.isWBManual = saved.isWBManual
        manualParams.wbKelvin = saved.wbKelvin
        manualParams.wbTint = saved.wbTint
        manualParams.isFocusManual = saved.isFocusManual
        manualParams.focusLensPosition = saved.focusLensPosition
        if let rawArea = saved.focusAreaModeRaw, let area = FocusAreaMode(rawValue: rawArea) {
            manualParams.focusAreaMode = area
        }
        if let rawRange = saved.focusRangeRaw, let range = FocusRangeOption(rawValue: rawRange) {
            manualParams.focusRange = range
        }
        if let smoothAF = saved.smoothAutoFocus { manualParams.smoothAutoFocus = smoothAF }
        if let trackOn = saved.subjectTrackingEnabled { subjectTrackingEnabled = trackOn }
        if let zoomSld = saved.showZoomSliderInLensPanel { showZoomSliderInLensPanel = zoomSld }

        if let unit = ShutterDisplayUnit(rawValue: saved.shutterDisplayUnitRaw) { shutterDisplayUnit = unit }
        isoAutoLockOnRecord = saved.isoAutoLockOnRecord
        awbAutoLockOnRecord = saved.awbAutoLockOnRecord
        if let extISO = saved.enableExpandableISO { enableExpandableISO = extISO }
        if let minISP = saved.minimalISPProcessing { minimalISPProcessing = minISP }
        if let ldc = saved.lensDistortionCorrection { lensDistortionCorrection = ldc }

        if let eis = GyroEISLevel(rawValue: saved.gyroEISLevelRaw) { gyroEISLevel = eis }
        if let isp = NativeISPStabilizationMode(rawValue: saved.nativeISPStabilizationRaw) { nativeISPStabilization = isp }
        if let gcsv = GCSVMode(rawValue: saved.gcsvModeRaw) { gcsvMode = gcsv }

        if let cp = ColorProfileOption(rawValue: saved.colorProfileRaw) { colorProfile = cp }
        if let cm = ColorMetadataTag(rawValue: saved.colorMetadataRaw) { colorMetadata = cm }
        enableGammaAssist = saved.enableGammaAssist
        if let rawEmbed = saved.embedLUTModeRaw, let parsedEmbed = EmbedLUTMode(rawValue: rawEmbed) {
            embedLUTMode = parsedEmbed
        }
        if let lm = LUTApplicationMode(rawValue: saved.lutModeRaw) { lutMode = lm }

        if let lutFileName = saved.activeLUTFileName,
           let matchedURL = savedLUTURLs.first(where: { $0.lastPathComponent == lutFileName }),
           let loaded = try? LUTParser.loadCube(from: matchedURL, device: metalPipeline.device) {
            activeLUT = loaded
        } else {
            activeLUT = nil
            if lutMode != .off { lutMode = .off }
        }

        if let c = VideoCodecOption(rawValue: saved.codecRaw) { codec = c }
        if let ct = VideoContainerOption(rawValue: saved.containerRaw) { container = ct }
        bitrateMbps = min(max(saved.bitrateMbps, 15.0), 150.0)
        if let gop = GOPLengthOption(rawValue: saved.gopLengthRaw) { gopLength = gop }
        autoExportToPhotos = saved.autoExportToPhotos
        if let syncNoDup = saved.syncPhotosNoDuplicate { syncPhotosNoDuplicate = syncNoDup }

        audioGainTrimDB = saved.audioGainTrimDB
        if let rawMic = saved.micModeRaw, let parsedMic = MicModeOption(rawValue: rawMic) {
            micMode = parsedMic
        } else if saved.preferAllMicsAudio == true {
            micMode = .stereoFull
        } else {
            micMode = .auto
        }
        isAllMicsAudioMode = (micMode == .stereoFull)

        if let vf = ViewfinderResolutionOption(rawValue: saved.viewfinderResolutionRaw) { viewfinderResolution = vf }
        if let st = ScopeType(rawValue: saved.scopeTypeRaw) { scopeType = st }
        if let showScope = saved.showMonitorScope { showMonitorScope = showScope }
        if let showEV = saved.showEVMeter { showEVMeter = showEV }
        enableZebra = saved.enableZebra
        zebraThresholdPercent = saved.zebraThresholdPercent
        enablePeaking = saved.enablePeaking
        if let pc = FocusPeakingColor(rawValue: saved.peakingColorRaw) { peakingColor = pc }
        enableFalseColor = saved.enableFalseColor
        if let fg = FrameGuideOption(rawValue: saved.frameGuideRaw) { frameGuide = fg }
        recordPriorityThrottle = saved.recordPriorityThrottle

        // Batch 1 optional fields
        if let rawOS = saved.offSpeedConformRaw, let parsedOS = OffSpeedConformOption(rawValue: rawOS) {
            offSpeedConform = parsedOS
        }
        if let tc = saved.enableTimecodeTrack { enableTimecodeTrack = tc }
        if let rawPM = saved.blackProMistLevelRaw, let parsedPM = BlackProMistLevel(rawValue: rawPM) {
            blackProMistLevel = parsedPM
        }
        if let bakePM = saved.blackProMistBakeToRecord { blackProMistBakeToRecord = bakePM }
        if let rawAC = saved.audioCodecRaw, let parsedAC = AudioCodecOption(rawValue: rawAC) {
            audioCodec = parsedAC
        }
        if let autoLvl = saved.audioAutoLevel { audioAutoLevel = autoLvl }
        if let rawLC = saved.audioLowCutRaw, let parsedLC = AudioLowCutOption(rawValue: rawLC) {
            audioLowCut = parsedLC
        }
        if let lim = saved.enableAudioLimiter { enableAudioLimiter = lim }
        if let mon = saved.enableHeadphoneMonitor { enableHeadphoneMonitor = mon }
        if let mix = saved.mixBackgroundMusic { mixBackgroundMusic = mix }
        if let hor = saved.showVirtualHorizon { showVirtualHorizon = hor }
        if let vol = saved.enableVolumeButtonRecord { enableVolumeButtonRecord = vol }
        if let dimSec = saved.autoDimOLEDAfterSeconds { autoDimOLEDAfterSeconds = dimSec }
        if let rfDur = saved.rackFocusDuration { rackFocusDuration = min(max(rfDur, 0.5), 3.0) }
    }

    // MARK: - Custom Camera Presets (C1 / C2 / C3)

    private static func presetKey(slot: Int) -> String {
        "opengatecam.cameraPreset.C\(slot)"
    }

    func refreshSavedPresetSlots() {
        var found = Set<Int>()
        for slot in 1...3 {
            if UserDefaults.standard.data(forKey: Self.presetKey(slot: slot)) != nil {
                found.insert(slot)
            }
        }
        savedPresetSlots = found
    }

    func saveCameraPreset(slot: Int) {
        guard (1...3).contains(slot) else { return }
        let snapshot = makeCurrentSettingsSnapshot()
        if let data = try? JSONEncoder().encode(snapshot) {
            UserDefaults.standard.set(data, forKey: Self.presetKey(slot: slot))
            refreshSavedPresetSlots()
            showTemporaryStatus("Preset C\(slot) tersimpan.")
        }
    }

    func loadCameraPreset(slot: Int) {
        guard !isRecording,
              (1...3).contains(slot),
              let data = UserDefaults.standard.data(forKey: Self.presetKey(slot: slot)),
              let saved = try? JSONDecoder().decode(PersistedAppSettings.self, from: data) else {
            showTemporaryWarning("Preset C\(slot) belum diisi.")
            return
        }
        applySettingsSnapshot(saved)
        targetFocalLengthMM = selectedLens.nativeFocalLengthMM
        syncDigitalZoomFactor()
        gyroEISController.setLevel(gyroEISLevel)
        audioManager.setAutoLevelEnabled(audioAutoLevel)
        audioManager.setGainTrimDB(audioGainTrimDB)
        audioManager.setLowCutOption(audioLowCut)
        audioManager.setLimiterEnabled(enableAudioLimiter)
        audioManager.setHeadphoneMonitorEnabled(enableHeadphoneMonitor)
        audioManager.setMixBackgroundMusicEnabled(mixBackgroundMusic)
        audioManager.applyMicMode(micMode, isFrontLens: selectedLens.isFront)
        reconfigureCamera()
        syncPipelineRenderConfig()
        savePersistedSettings()
        showTemporaryStatus("Preset C\(slot) dimuat.")
    }

    func clearCameraPreset(slot: Int) {
        guard (1...3).contains(slot) else { return }
        UserDefaults.standard.removeObject(forKey: Self.presetKey(slot: slot))
        refreshSavedPresetSlots()
        showTemporaryStatus("Preset C\(slot) dihapus.")
    }

    // MARK: - Subsystem Wiring

    private func wireSubsystems() {
        let pipeline = self.metalPipeline
        let writer = self.videoWriter
        let eis = self.gyroEISController
        let gcsv = self.gcsvLogger
        let audio = self.audioManager
        let tracker = self.subjectTracker

        eis.onNewMotionSample = { sample in
            gcsv.appendMotionSample(sample)
        }

        eis.onHorizonUpdate = { [weak self] rollDeg, pitchDeg in
            guard let self, self.showVirtualHorizon else { return }
            self.horizonRollDegrees = rollDeg
            self.horizonPitchDegrees = pitchDeg
        }

        writer.onFirstVideoFramePTS = { ptsSeconds in
            gcsv.markFirstVideoFrame(ptsSeconds: ptsSeconds)
        }

        tracker.onTrackingUpdate = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.subjectTrackingState = state
                guard let tracked = state else {
                    if self.manualParams.focusAreaMode == .center || self.manualParams.focusAreaMode == .wideAuto {
                        self.cameraEngine.resetFocusAndExposureToCenter()
                    }
                    return
                }
                // Movement Deadzone (~3.5% screen) + 0.35s cooldown prevents constant AF resets & focus hunting!
                let now = CACurrentMediaTime()
                let dist = hypot(
                    tracked.centerPoint.x - self.lastAppliedFocusPoint.x,
                    tracked.centerPoint.y - self.lastAppliedFocusPoint.y
                )
                if dist >= 0.035 && (now - self.lastTrackingFocusUpdateTime >= 0.35) {
                    self.lastTrackingFocusUpdateTime = now
                    self.lastAppliedFocusPoint = tracked.centerPoint
                    self.cameraEngine.setPointOfInterest(
                        tracked.centerPoint,
                        isContinuousTracking: true,
                        updateExposure: false
                    )
                }
            }
        }

        cameraEngine.onVideoSampleBuffer = { [weak self] sampleBuffer, hostPTSSeconds, fov, intrinsics, isFront in
            guard let self, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
            let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)

            self.opticalLock.lock()
            if let k = intrinsics { self.latestIntrinsicMatrix = k }
            if fov > 10.0 { self.latestHorizontalFOVDegrees = fov }
            self.opticalLock.unlock()

            // Lightweight Vision subject tracking (~15 Hz cap, non-blocking)
            if tracker.isActive {
                tracker.processPixelBuffer(pixelBuffer)
            }

            let (homography, eisScale) = eis.homographyForFrame(
                ptsSeconds: hostPTSSeconds,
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
                    hostTimeSeconds: hostPTSSeconds,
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
            let processed = audio.processAndFilterAudioSampleBuffer(sampleBuffer)
            if writer.isRecording {
                writer.appendAudio(sampleBuffer: processed)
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
                self.liveExposureOffsetEV = telemetry.exposureTargetOffsetEV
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

        audio.onAudioFormatNeedsRefresh = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isRecording else { return }
                self.cameraEngine.refreshAudioInputConnection()
            }
        }

        audio.onRouteChanged = { [weak self] snapshot in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.audioInputs = snapshot.inputs
                self.activeAudioInputName = snapshot.activeDisplayName
                self.compactAudioInputName = snapshot.compactDisplayName
                self.externalAudioInputName = snapshot.externalInputName
                self.audioDataSources = snapshot.dataSources
                self.selectedAudioDataSourceID = snapshot.selectedDataSourceID
                self.isAllMicsAudioMode = snapshot.isAllMicsMode
                self.supportedPolarPatterns = snapshot.supportedPolarPatterns
                self.selectedPolarPattern = snapshot.selectedPolarPattern
                self.isHeadphoneOutputConnected = snapshot.isHeadphoneOutputConnected
                self.activeAudioOutputName = snapshot.activeOutputName
                if let warn = snapshot.hotPlugWarning {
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
                self.audioManager.updateInterfaceOrientation(orient)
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
        let orient = currentInterfaceOrientation()
        audioManager.configureSession(sampleRate: 48_000)
        audioManager.updateInterfaceOrientation(orient)
        audioManager.setAutoLevelEnabled(audioAutoLevel)
        audioManager.setGainTrimDB(audioGainTrimDB)
        audioManager.setLowCutOption(audioLowCut)
        audioManager.setLimiterEnabled(enableAudioLimiter)
        audioManager.setHeadphoneMonitorEnabled(enableHeadphoneMonitor)
        audioManager.setMixBackgroundMusicEnabled(mixBackgroundMusic)
        audioManager.applyMicMode(micMode, isFrontLens: selectedLens.isFront)
        externalMonitorManager.startObserving(pipeline: metalPipeline)
        gyroEISController.setInterfaceOrientation(orient)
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
        case .inactive:
            savePersistedSettings()
        case .background:
            savePersistedSettings()
            if isRecording { stopRecording() }
            if torchLevel > 0.0 {
                torchLevel = 0.0
                cameraEngine.setTorchLevel(0.0)
            }
            cameraEngine.stopSession()
            gyroEISController.stopUpdates()
            UIApplication.shared.isIdleTimerDisabled = false
        default:
            break
        }
    }

    func pauseMainSessionForSpecialMode(completion: (() -> Void)? = nil) {
        guard !isRecording else { return }
        if torchLevel > 0.0 {
            torchLevel = 0.0
            cameraEngine.setTorchLevel(0.0)
        }
        gyroEISController.stopUpdates()
        cameraEngine.stopSession {
            completion?()
        }
    }

    func resumeMainSessionAfterSpecialMode() {
        audioManager.applyMicMode(micMode, isFrontLens: selectedLens.isFront)
        gyroEISController.startUpdates()
        cameraEngine.resumeSessionIfConfigured()
        refreshMediaLibrary()
        refreshClipAndStorageInfo()
    }

    // MARK: - Camera, Lenses & Pure Digital Zoom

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
            minimalISPProcessing: minimalISPProcessing,
            lensDistortionCorrection: lensDistortionCorrection,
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
            minimalISPProcessing: minimalISPProcessing,
            lensDistortionCorrection: lensDistortionCorrection,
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
        supportsTorch = snapshot.supportsTorch
        if !snapshot.supportsTorch {
            torchLevel = 0.0
        }
        deviceBounds = snapshot.bounds

        if !enableExpandableISO && manualParams.iso > snapshot.bounds.maxISO {
            manualParams.iso = snapshot.bounds.maxISO
        }

        if !snapshot.bounds.supportsManualFocus && manualParams.isFocusManual {
            manualParams.isFocusManual = false
        }

        if targetFocalLengthMM < snapshot.lens.nativeFocalLengthMM {
            targetFocalLengthMM = snapshot.lens.nativeFocalLengthMM
        }
        syncDigitalZoomFactor()

        lensCalibration = GCSVLogger.calibration(for: snapshot.lens)
        audioManager.updateActiveLens(isFrontLens: snapshot.lens.isFront)
        metalPipeline.resetTemporalHistory()
        syncPipelineRenderConfig()
        refreshClipAndStorageInfo()
    }

    func selectLens(_ lens: CameraLens) {
        guard !isRecording, availableLenses.contains(lens) else { return }
        stopSmoothZoomAnimation()
        subjectTracker.stopTracking()
        if lens == selectedLens {
            resetDigitalZoomToNative()
            return
        }
        selectedLens = lens
        selectedUnlockedFormatID = nil
        targetFocalLengthMM = lens.nativeFocalLengthMM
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

    // MARK: - Smooth Cubic-Bezier Logarithmic Digital Zoom + Manual Slider

    func selectDigitalZoomPreset(_ preset: FocalLengthPreset) {
        let minMM = selectedLens.nativeFocalLengthMM
        let maxMM = minMM * 4.0
        guard preset.focalMM >= minMM - 0.5 else {
            showTemporaryWarning("Lensa aktif \(selectedLens.focalLengthLabel) sudah lebih zoom dari \(preset.label).")
            return
        }
        let target = min(maxMM, max(minMM, preset.focalMM))
        animateFocalLengthMM(to: target)
    }

    func resetDigitalZoomToNative() {
        animateFocalLengthMM(to: selectedLens.nativeFocalLengthMM)
    }

    /// Direct manual zoom update (used by the vertical Zoom Slider — cancels any running Bezier animation).
    func setFocalLengthMM(_ mm: Double) {
        stopSmoothZoomAnimation()
        applyImmediateFocalLengthMM(mm)
    }

    func stepFocalLengthMM(by deltaMM: Double) {
        animateFocalLengthMM(to: targetFocalLengthMM + deltaMM, duration: 0.18)
    }

    private func applyImmediateFocalLengthMM(_ mm: Double) {
        let minMM = selectedLens.nativeFocalLengthMM
        let maxMM = minMM * 4.0
        targetFocalLengthMM = min(max(mm, minMM), maxMM)
        syncDigitalZoomFactor()
    }

    private func animateFocalLengthMM(to destinationMM: Double, duration: CFTimeInterval = 0.34) {
        let minMM = selectedLens.nativeFocalLengthMM
        let maxMM = minMM * 4.0
        let clampedTarget = min(max(destinationMM, minMM), maxMM)

        guard abs(clampedTarget - targetFocalLengthMM) > 0.05 else {
            applyImmediateFocalLengthMM(clampedTarget)
            return
        }

        stopSmoothZoomAnimation()
        zoomAnimFromMM = max(minMM, targetFocalLengthMM)
        zoomAnimToMM = clampedTarget
        zoomAnimDuration = max(0.08, duration)
        zoomAnimStartTime = CACurrentMediaTime()

        let proxy = ZoomDisplayLinkProxy { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleSmoothZoomTick()
            }
        }
        zoomDisplayLinkProxy = proxy
        let link = CADisplayLink(target: proxy, selector: #selector(ZoomDisplayLinkProxy.onDisplayLinkTick))
        link.add(to: .main, forMode: .common)
        zoomDisplayLink = link
    }

    private func stopSmoothZoomAnimation() {
        zoomDisplayLink?.invalidate()
        zoomDisplayLink = nil
        zoomDisplayLinkProxy = nil
    }

    private func handleSmoothZoomTick() {
        let elapsed = CACurrentMediaTime() - zoomAnimStartTime
        let t = min(max(elapsed / zoomAnimDuration, 0.0), 1.0)
        // iOS-style Cubic-Bezier (0.25, 0.1, 0.25, 1.0) + logarithmic focal-length interpolation
        let eased = Self.solveCubicBezier(t: t, p1x: 0.25, p1y: 0.1, p2x: 0.25, p2y: 1.0)
        let logFrom = log(max(1.0, zoomAnimFromMM))
        let logTo = log(max(1.0, zoomAnimToMM))
        let currentMM = exp(logFrom + (logTo - logFrom) * eased)

        applyImmediateFocalLengthMM(currentMM)

        if t >= 1.0 {
            applyImmediateFocalLengthMM(zoomAnimToMM)
            stopSmoothZoomAnimation()
        }
    }

    private static func solveCubicBezier(t: Double, p1x: Double, p1y: Double, p2x: Double, p2y: Double) -> Double {
        if t <= 0.0 { return 0.0 }
        if t >= 1.0 { return 1.0 }
        let cx = 3.0 * p1x
        let bx = 3.0 * (p2x - p1x) - cx
        let ax = 1.0 - cx - bx
        let cy = 3.0 * p1y
        let by = 3.0 * (p2y - p1y) - cy
        let ay = 1.0 - cy - by

        var u = t
        for _ in 0..<5 {
            let x = ((ax * u + bx) * u + cx) * u - t
            let dx = (3.0 * ax * u + 2.0 * bx) * u + cx
            if abs(dx) < 1e-6 { break }
            u = min(max(u - x / dx, 0.0), 1.0)
        }
        return ((ay * u + by) * u + cy) * u
    }

    // MARK: - Tap-to-Focus, Focus Area/Range & Subject Tracking

    func setFocusAreaMode(_ mode: FocusAreaMode) {
        if mode == .manual && !deviceBounds.supportsManualFocus {
            showTemporaryWarning("Lensa \(selectedLens.label) adalah fixed-focus.")
            return
        }
        tapFocusIndicatorUV = nil
        if mode != .tapSpot {
            subjectTracker.stopTracking()
        }
        updateFocus { p in
            p.focusAreaMode = mode
            p.isFocusManual = (mode == .manual)
            if mode == .manual {
                p.focusLensPosition = liveFocusPosition
            }
        }
    }

    func setFocusRange(_ range: FocusRangeOption) {
        updateFocus { p in
            p.focusRange = range
        }
    }

    func setSmoothAutoFocus(_ enabled: Bool) {
        updateFocus { p in
            p.smoothAutoFocus = enabled
        }
    }

    func setSubjectTrackingEnabled(_ enabled: Bool) {
        subjectTrackingEnabled = enabled
        if !enabled {
            subjectTracker.stopTracking()
        }
    }

    /// Handles a tap inside the fitted video preview (`previewUV` in `[0..1]`, top-left origin).
    /// Maps accurately through front-camera mirror, Live Gyro-EIS crop, and Digital Zoom!
    func handleTapToFocus(atPreviewNormalizedPoint previewUV: CGPoint) {
        var u = previewUV.x
        let v = previewUV.y

        if selectedLens.isFront && mirrorFrontPreview {
            u = 1.0 - u
        }

        // Map cropped preview UV (EIS crop / Digital Zoom) back to full sensor frame UV
        let zoom = max(1.0, currentDigitalZoomFactor)
        let eisCrop = Double(gyroEISLevel.uvScale)
        let combinedScale = max(0.15, min(1.0, eisCrop / zoom))
        let frameU = (u - 0.5) * combinedScale + 0.5
        let frameV = (v - 0.5) * combinedScale + 0.5
        let framePoint = CGPoint(
            x: min(max(frameU, 0.02), 0.98),
            y: min(max(frameV, 0.02), 0.98)
        )

        // Switch cleanly into Tap/Spot AF mode
        manualParams.focusAreaMode = .tapSpot
        if manualParams.isFocusManual && deviceBounds.supportsManualFocus {
            manualParams.isFocusManual = false
        }

        lastAppliedFocusPoint = framePoint
        lastTrackingFocusUpdateTime = CACurrentMediaTime()
        cameraEngine.setPointOfInterest(framePoint, isContinuousTracking: false, updateExposure: true)

        if subjectTrackingEnabled {
            tapFocusIndicatorUV = nil
            subjectTracker.startTracking(atNormalizedPoint: framePoint)
        } else {
            // Plain Tap-to-Focus (0% Vision load!) with clean 2-second focus box
            subjectTracker.stopTracking()
            tapFocusIndicatorUV = previewUV
            tapIndicatorDismissTask?.cancel()
            tapIndicatorDismissTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled else { return }
                self?.tapFocusIndicatorUV = nil
            }
        }
    }

    func clearSubjectTracking() {
        subjectTracker.stopTracking()
        tapFocusIndicatorUV = nil
        if manualParams.focusAreaMode == .tapSpot {
            manualParams.focusAreaMode = .wideAuto
        }
        cameraEngine.resetFocusAndExposureToCenter()
    }

    /// Shows a clean 2-second floating WB pop-up when tapping WB icon presets or dragging Kelvin.
    func showWBPopup(_ text: String) {
        wbPopupMessage = text
        wbPopupDismissTask?.cancel()
        wbPopupDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            self?.wbPopupMessage = nil
        }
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

    // MARK: - Fast-Path Live Manual Controls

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
                p.isShutterManual = true
                p.shutterSeconds = 1.0 / max(targetFPS * 2.0, 1.0)
            } else {
                p.isShutterManual = false
            }
        }
    }

    func toggleShutterManual() {
        updateExposure { p in
            if p.isShutterLocked {
                p.isShutterManual = false
                p.lock180ShutterAngle = false
            } else {
                p.isShutterManual = true
                p.shutterSeconds = max(liveShutterSeconds, deviceBounds.minExposureSeconds)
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
        if manualParams.isFocusManual {
            setFocusAreaMode(.wideAuto)
        } else {
            setFocusAreaMode(.manual)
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

    // MARK: - LED Flash / Torch Continuous Control (0–100%)

    func setTorchLevel(_ level: Double) {
        guard supportsTorch else {
            torchLevel = 0.0
            cameraEngine.setTorchLevel(0.0)
            return
        }
        let clamped = min(max(level, 0.0), 1.0)
        torchLevel = clamped
        if clamped > 0.01 {
            lastNonZeroTorchLevel = clamped
        }
        cameraEngine.setTorchLevel(Float(clamped))
    }

    func toggleTorchQuick() {
        guard supportsTorch else { return }
        if torchLevel > 0.005 {
            setTorchLevel(0.0)
        } else {
            setTorchLevel(max(lastNonZeroTorchLevel, 0.25))
        }
    }

    // MARK: - Expandable ISO (up to 25600) & Minimal ISP Clean Sensor Mode

    func setExpandableISO(_ enabled: Bool) {
        enableExpandableISO = enabled
        if !enabled && manualParams.iso > deviceBounds.maxISO {
            manualParams.iso = deviceBounds.maxISO
            cameraEngine.applyExposureOnly(manualParams, baseFPS: targetFPS)
        }
        syncPipelineRenderConfig()
    }

    func setMinimalISPProcessing(_ enabled: Bool) {
        minimalISPProcessing = enabled
        cameraEngine.setMinimalISPProcessing(enabled)
        showTemporaryStatus(enabled ? "Minimal ISP ON (Clean Sensor)" : "Minimal ISP OFF (Standard Apple ISP)")
    }

    func setLensDistortionCorrection(_ enabled: Bool) {
        lensDistortionCorrection = enabled
        cameraEngine.setLensDistortionCorrection(enabled)
        showTemporaryStatus(enabled ? "Koreksi Distorsi Lensa ON (Lurus / Gyroflow Ready)" : "Koreksi Distorsi Lensa OFF (Raw Fisheye)")
    }

    func applyMaxRawLikePreset() {
        guard !isRecording else { return }
        minimalISPProcessing = true
        cameraEngine.setMinimalISPProcessing(true)
        codec = .hevc10Bit
        gopLength = .allIntra
        bitrateMbps = 150.0
        refreshClipAndStorageInfo()
        showTemporaryStatus("Max Raw-Like: Minimal ISP + HEVC 10-bit All-I 150 Mbps")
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
            if !colorMetadata.isBT2020Family {
                colorMetadata = .ituR2020
            }
        } else if !profile.usesSoftwareLog && !isRecording {
            colorMetadata = activeColorSpaceName == "P3 D65" ? .displayP3 : .rec709Neutral
        }
        syncPipelineRenderConfig()
    }

    func setColorMetadata(_ tag: ColorMetadataTag) {
        guard !isRecording else { return }
        colorMetadata = tag
        if tag.requires10BitHEVC && codec != .hevc10Bit {
            codec = .hevc10Bit
            showTemporaryStatus("Codec otomatis ke HEVC 10-bit untuk tag \(tag == .ituR2020PQ ? "PQ" : "HLG").")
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

        let effectiveScope: ScopeType
        if !showMonitorScope {
            effectiveScope = .off
        } else if recordPriorityThrottle && thermalLevel.shouldThrottle && scopeType != .histogram {
            effectiveScope = .off
        } else {
            effectiveScope = scopeType
        }
        metalPipeline.scopesEngine.setScopeType(effectiveScope)

        metalPipeline.updateConfig { cfg in
            cfg.colorProfile = colorProfile
            cfg.logConstants = logConst
            cfg.colorMetadata = colorMetadata
            cfg.enableGammaAssist = enableGammaAssist
            cfg.isoDigitalGain = activeISODigitalGain
            cfg.proMistLevel = blackProMistLevel
            cfg.proMistBakeToRecord = blackProMistBakeToRecord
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

    func setMicMode(_ mode: MicModeOption) {
        micMode = mode
        isAllMicsAudioMode = (mode == .stereoFull)
        audioManager.applyMicMode(mode, isFrontLens: selectedLens.isFront)
    }

    func selectAllMicsAudio() { setMicMode(.stereoFull) }
    func selectAudioInput(uid: String) { audioManager.selectInput(uid: uid) }
    func selectAudioDataSource(id: Int) { audioManager.selectDataSource(id: id) }
    func selectAudioPolarPattern(rawValue: String) { audioManager.selectPolarPattern(rawValue: rawValue) }
    func setAudioGainTrim(_ db: Float) {
        audioGainTrimDB = db
        audioManager.setGainTrimDB(db)
    }

    func setAudioAutoLevel(_ enabled: Bool) {
        audioAutoLevel = enabled
        audioManager.setAutoLevelEnabled(enabled)
    }

    func setAudioLowCut(_ option: AudioLowCutOption) {
        audioLowCut = option
        audioManager.setLowCutOption(option)
    }

    func setAudioLimiter(_ enabled: Bool) {
        enableAudioLimiter = enabled
        audioManager.setLimiterEnabled(enabled)
    }

    func setHeadphoneMonitor(_ enabled: Bool) {
        enableHeadphoneMonitor = enabled
        audioManager.setHeadphoneMonitorEnabled(enabled)
    }

    func setMixBackgroundMusic(_ enabled: Bool) {
        mixBackgroundMusic = enabled
        audioManager.setMixBackgroundMusicEnabled(enabled)
    }

    // MARK: - Rack Focus Otomatis A <-> B (Cubic-Bezier)

    func setRackFocusPointA() {
        guard deviceBounds.supportsManualFocus else {
            showTemporaryWarning("Lensa \(selectedLens.focalLengthLabel) fixed-focus (pakai 26mm / 52mm).")
            return
        }
        let pos = manualParams.isFocusManual ? manualParams.focusLensPosition : liveFocusPosition
        rackFocusPointA = pos
        rackFocusAtB = false
        showTemporaryStatus(String(format: "Rack Focus A disimpan (%.2f)", pos))
    }

    func setRackFocusPointB() {
        guard deviceBounds.supportsManualFocus else {
            showTemporaryWarning("Lensa \(selectedLens.focalLengthLabel) fixed-focus (pakai 26mm / 52mm).")
            return
        }
        let pos = manualParams.isFocusManual ? manualParams.focusLensPosition : liveFocusPosition
        rackFocusPointB = pos
        rackFocusAtB = true
        showTemporaryStatus(String(format: "Rack Focus B disimpan (%.2f)", pos))
    }

    func clearRackFocusPoints() {
        stopRackFocusAnimation()
        rackFocusPointA = nil
        rackFocusPointB = nil
        rackFocusAtB = false
    }

    func triggerRackFocusPull() {
        guard deviceBounds.supportsManualFocus else { return }
        guard let ptA = rackFocusPointA, let ptB = rackFocusPointB else {
            showTemporaryWarning("Set dulu titik Fokus A dan B di panel Focus.")
            return
        }
        let currentPos = manualParams.isFocusManual ? manualParams.focusLensPosition : liveFocusPosition
        let targetIsB = !rackFocusAtB
        let dest = targetIsB ? ptB : ptA

        subjectTracker.stopTracking()
        manualParams.focusAreaMode = .manual
        manualParams.isFocusManual = true
        manualParams.focusLensPosition = currentPos

        rackAnimFromPos = currentPos
        rackAnimToPos = dest
        rackAnimStartTime = CACurrentMediaTime()
        rackFocusAtB = targetIsB
        isRackFocusRunning = true

        stopRackFocusDisplayLinkOnly()
        let proxy = ZoomDisplayLinkProxy { [weak self] in
            Task { @MainActor [weak self] in
                self?.stepRackFocusAnimation()
            }
        }
        let link = CADisplayLink(target: proxy, selector: #selector(ZoomDisplayLinkProxy.onDisplayLinkTick))
        link.add(to: .main, forMode: .common)
        rackDisplayLinkProxy = proxy
        rackDisplayLink = link
    }

    private func stepRackFocusAnimation() {
        let elapsed = CACurrentMediaTime() - rackAnimStartTime
        let duration = max(rackFocusDuration, 0.25)
        let t = min(max(elapsed / duration, 0.0), 1.0)
        // Smooth Cinema S-curve Cubic-Bezier (ease-in-out)
        let eased = t * t * (3.0 - 2.0 * t)
        let pos = rackAnimFromPos + (rackAnimToPos - rackAnimFromPos) * Float(eased)
        manualParams.focusLensPosition = min(max(pos, 0.0), 1.0)
        cameraEngine.applyFocusOnly(manualParams)

        if t >= 1.0 {
            stopRackFocusAnimation()
        }
    }

    private func stopRackFocusDisplayLinkOnly() {
        rackDisplayLink?.invalidate()
        rackDisplayLink = nil
        rackDisplayLinkProxy = nil
    }

    func stopRackFocusAnimation() {
        stopRackFocusDisplayLinkOnly()
        isRackFocusRunning = false
    }

    // MARK: - Recording Control (Crash-Safe 5s + Pause/Resume + Off-Speed + tmcd)

    func toggleRecording() {
        if isRecording { stopRecording() } else { startRecording() }
    }

    func togglePauseRecording() {
        guard isRecording else { return }
        if isRecordingPaused {
            videoWriter.resume()
            recordingStartDate = Date()
            isRecordingPaused = false
            showTemporaryStatus("Lanjut rekam (Resume)")
        } else {
            if let start = recordingStartDate {
                accumulatedRecordedSeconds += Date().timeIntervalSince(start)
            }
            recordingStartDate = nil
            videoWriter.pause()
            isRecordingPaused = true
            isOLEDDimmed = false
            showTemporaryStatus("Rekaman dijeda (Paused)")
        }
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
        let isLandscapeLeft = currentInterfaceOrientation() == .landscapeLeft

        let (fileMeta, generatedCubeText) = buildVideoFileMetadata(
            clip: clip,
            outputDimensions: outDims,
            willLogGCSV: shouldLogGCSV
        )
        pendingCubeTextForRecording = generatedCubeText

        let config = VideoWriterConfiguration(
            clip: clip,
            fileType: container.avFileType,
            width: Int(outDims.width),
            height: Int(outDims.height),
            codec: codec,
            bitrateMbps: bitrateMbps,
            gopLength: gopLength,
            targetFPS: targetFPS,
            offSpeedConformFPS: effectiveOffSpeedConformFPS,
            audioCodec: audioCodec,
            enableTimecodeTrack: enableTimecodeTrack,
            colorMetadata: colorMetadata,
            fileMetadata: fileMeta,
            recommendedAudioSettings: cameraEngine.recommendedAudioSettings(for: container.avFileType)
        )

        do {
            cameraEngine.setRotationLocked(true)
            metalPipeline.resetTemporalHistory()

            if isoAutoLockOnRecord && !manualParams.isExposureManual {
                cameraEngine.lockExposureAtCurrentValues()
                isExposureLockedForRecord = true
            }

            if awbAutoLockOnRecord && !manualParams.isWBManual {
                cameraEngine.lockWhiteBalanceAtCurrentGains()
                isAWBLockedForRecord = true
            }

            if shouldLogGCSV {
                opticalLock.lock()
                let capturedK = latestIntrinsicMatrix
                let capturedFOV = latestHorizontalFOVDegrees
                opticalLock.unlock()

                let opticalInfo = GyroflowClipOpticalInfo(
                    lens: selectedLens,
                    captureWidth: Int(activeCaptureDimensions.width),
                    captureHeight: Int(activeCaptureDimensions.height),
                    outputWidth: Int(outDims.width),
                    outputHeight: Int(outDims.height),
                    fps: targetFPS,
                    horizontalFOVDegrees: capturedFOV,
                    digitalZoomFactor: currentDigitalZoomFactor,
                    intrinsicMatrix: capturedK
                )

                gcsvLogger.beginSession(
                    gcsvURL: clip.sidecarGCSVURL,
                    gyroflowURL: clip.sidecarGyroflowURL,
                    videoFileName: clip.fileName,
                    lens: selectedLens,
                    opticalInfo: opticalInfo,
                    liveEISActive: gyroEISLevel.isActive,
                    isLandscapeLeft: isLandscapeLeft
                )
            }

            try videoWriter.start(configuration: config)
            isRecording = true
            isRecordingPaused = false
            isOLEDDimmed = false
            isGCSVRecordingActive = shouldLogGCSV
            droppedFrameCount = 0
            accumulatedRecordedSeconds = 0
            recordingDuration = 0
            recordingStartDate = Date()
            activeRecordingClipName = clip.fileName
            startRecordingTimer()
            refreshClipAndStorageInfo()
        } catch {
            cameraEngine.setRotationLocked(false)
            if isExposureLockedForRecord {
                cameraEngine.restoreAutoExposure(biasEV: manualParams.exposureBiasEV)
                isExposureLockedForRecord = false
            }
            if isAWBLockedForRecord {
                cameraEngine.restoreAutoWhiteBalance()
                isAWBLockedForRecord = false
            }
            if shouldLogGCSV { gcsvLogger.finishSessionWithPostRoll() }
            pendingCubeTextForRecording = nil
            clipStore.removeEmptyClipIfNeeded(at: clip.videoURL)
            errorBanner = error.localizedDescription
            refreshClipAndStorageInfo()
        }
    }

    private func stopRecording() {
        guard isRecording else { return }

        stopRecordingTimer()
        isRecording = false
        isRecordingPaused = false
        isOLEDDimmed = false
        accumulatedRecordedSeconds = 0
        let wasLoggingGCSV = isGCSVRecordingActive
        isGCSVRecordingActive = false
        let shouldSyncNoDup = syncPhotosNoDuplicate
        let shouldExportPhotos = autoExportToPhotos || shouldSyncNoDup
        let cubeTextToSave = pendingCubeTextForRecording
        pendingCubeTextForRecording = nil

        if isExposureLockedForRecord {
            cameraEngine.restoreAutoExposure(biasEV: manualParams.exposureBiasEV)
            isExposureLockedForRecord = false
        }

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
                var savedCube = false
                if let cubeText = cubeTextToSave {
                    do {
                        try cubeText.write(to: clip.sidecarCubeURL, atomically: true, encoding: .utf8)
                        savedCube = true
                        self.refreshMediaLibrary()
                    } catch {}
                }
                let gcsvSuffix = wasLoggingGCSV ? " + .gcsv + .gyroflow" : ""
                let cubeSuffix = savedCube ? " + .cube" : ""
                if shouldExportPhotos {
                    Task {
                        let syncResult = await self.clipStore.syncVideoToPhotos(
                            videoURL: clip.videoURL,
                            baseName: clip.baseName,
                            removeLocalAfterSync: shouldSyncNoDup
                        )
                        await MainActor.run {
                            self.refreshMediaLibrary()
                            self.refreshClipAndStorageInfo()
                            switch syncResult {
                            case .success:
                                if shouldSyncNoDup {
                                    self.showTemporaryStatus("Sync ke Photos (No Duplikat): \(clip.baseName)\(gcsvSuffix)\(cubeSuffix)")
                                } else {
                                    self.showTemporaryStatus("Tersimpan + Photos: \(clip.fileName)\(gcsvSuffix)\(cubeSuffix)")
                                }
                            case .failure(let err):
                                self.errorBanner = err.localizedDescription
                            }
                        }
                    }
                } else {
                    self.showTemporaryStatus("Tersimpan: \(clip.fileName)\(gcsvSuffix)\(cubeSuffix)")
                }
            case .failure(let error):
                self.errorBanner = error.localizedDescription
            }
        }
    }

    // MARK: - Media Library, Custom Storage Folder & Apple Photos Sync

    func syncStorageFolderMetadata() {
        activeStorageFolderName = clipStore.activeFolderDisplayName
        isUsingCustomFolder = clipStore.isUsingCustomFolder
    }

    func setCustomStorageFolder(url: URL) {
        guard !isRecording else { return }
        switch clipStore.setCustomFolder(url: url) {
        case .success(let folderName):
            syncStorageFolderMetadata()
            refreshClipAndStorageInfo()
            refreshMediaLibrary()
            showTemporaryStatus("Folder penyimpanan: \(folderName)")
        case .failure(let err):
            errorBanner = err.localizedDescription
        }
    }

    func resetStorageFolderToDefault() {
        guard !isRecording else { return }
        clipStore.resetToDefaultFolder()
        syncStorageFolderMetadata()
        refreshClipAndStorageInfo()
        refreshMediaLibrary()
        showTemporaryStatus("Folder penyimpanan kembali ke Default (OpenGateCam/Clips)")
    }

    func exportGyroflowLensProfilesToFolder() {
        let dir = clipStore.clipsDirectoryURL.appendingPathComponent("GyroflowProfiles", isDirectory: true)
        let files = GCSVLogger.exportLensProfilesJSON(to: dir)
        if files.isEmpty {
            errorBanner = "Gagal membuat file Lens Profile JSON."
        } else {
            showTemporaryStatus("Tersimpan \(files.count) profil lensa di \(activeStorageFolderName)/GyroflowProfiles/")
        }
    }

    func refreshMediaLibrary() { recordedClips = clipStore.listRecordedClips() }

    func requestPhotosReadAndRefreshMedia() {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            Task {
                _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
                await MainActor.run {
                    self.refreshMediaLibrary()
                }
            }
        } else {
            refreshMediaLibrary()
        }
    }

    func deleteRecordedClip(_ item: RecordedClipItem) {
        Task {
            await clipStore.deleteClip(item)
            await MainActor.run {
                self.refreshMediaLibrary()
                self.refreshClipAndStorageInfo()
            }
        }
    }

    func syncClipToPhotos(_ item: RecordedClipItem, removeLocalDuplicate: Bool) {
        guard let url = item.videoURL else { return }
        Task {
            let res = await clipStore.syncVideoToPhotos(
                videoURL: url,
                baseName: item.baseName,
                removeLocalAfterSync: removeLocalDuplicate
            )
            await MainActor.run {
                self.refreshMediaLibrary()
                self.refreshClipAndStorageInfo()
                switch res {
                case .success:
                    self.showTemporaryStatus(
                        removeLocalDuplicate
                            ? "Dipindah ke Photos (tanpa duplikat)"
                            : "Disalin ke Photos (Album OpenGateCam)"
                    )
                case .failure(let err):
                    self.errorBanner = err.localizedDescription
                }
            }
        }
    }

    func exportClipToPhotos(_ item: RecordedClipItem) {
        syncClipToPhotos(item, removeLocalDuplicate: syncPhotosNoDuplicate)
    }

    // MARK: - Timers & Formatters

    private func buildVideoFileMetadata(
        clip: ClipDescriptor,
        outputDimensions: CMVideoDimensions,
        willLogGCSV: Bool
    ) -> (VideoFileMetadata, String?) {
        let codecDetail = "\(codec.label) \(Int(bitrateMbps)) Mbps GOP \(gopLength.rawValue)"
        let colorSpaceDetail: String
        let gammaDetail: String
        switch colorProfile {
        case .rec709:
            colorSpaceDetail = "\(activeColorSpaceName) (Tag: \(colorMetadata.label))"
            gammaDetail = "Rec.709 Gamma"
        case .appleLogGen1:
            colorSpaceDetail = "Rec.2020 Gamut (Tag: \(colorMetadata.label))"
            gammaDetail = "Apple Log Gen 1 OETF"
        case .appleLog2Slot:
            colorSpaceDetail = "Apple Wide Gamut (Tag: \(colorMetadata.label))"
            gammaDetail = "Apple Log 2 OETF"
        }

        let lensDetail = "\(selectedLens.fullName) @ \(effectiveFocalLengthLabel)"
        let curISO = Int((manualParams.isExposureManual ? manualParams.iso : liveISO).rounded())
        let curWB = Int((manualParams.isWBManual ? manualParams.wbKelvin : liveWBKelvin).rounded())
        let curTint = Int((manualParams.isWBManual ? manualParams.wbTint : liveWBTint).rounded())
        let lutDesc = (lutMode == .burnIn && activeLUT != nil) ? "Burn-In (\(activeLUT!.title))" : "Clean"
        let fpsStr = abs(targetFPS.rounded() - targetFPS) < 0.05 ? "\(Int(targetFPS.rounded()))" : String(format: "%.2f", targetFPS)

        // Optional Non-Destructive Meta-LUT & Display LUT x33 Embedding (mcpro24fps-style)
        var metaLUTJSON: String?
        var lut33Zlib: Data?
        var generatedCubeText: String?

        let shouldEmbedLUT = embedLUTMode != .off &&
            lutMode != .burnIn &&
            (colorProfile.usesSoftwareLog || (lutMode == .previewOnly && activeLUT != nil))

        if shouldEmbedLUT {
            let logConst = LogProfiles.activeConstants(for: colorProfile)
            let payload = EmbeddedMetaLUTPayload(
                version: 1,
                mode: embedLUTMode.rawValue,
                colorProfile: colorProfile.rawValue,
                colorProfileLabel: colorProfile.shortLabel,
                logConstants: logConst,
                gammaAssistEnabled: enableGammaAssist,
                activeLUTFileName: (lutMode == .previewOnly) ? activeLUT?.fileURL.lastPathComponent : nil,
                activeLUTTitle: (lutMode == .previewOnly) ? activeLUT?.title : nil,
                wbKelvin: Float(curWB),
                wbTint: Float(curTint),
                iso: Float(curISO),
                createdAtISO: ISO8601DateFormatter().string(from: Date())
            )
            if let encoded = try? JSONEncoder().encode(payload),
               let jsonString = String(data: encoded, encoding: .utf8) {
                metaLUTJSON = jsonString
            }

            if embedLUTMode == .displayLUT33 {
                let cubeTitle: String
                if lutMode == .previewOnly, let lut = activeLUT {
                    cubeTitle = "\(clip.baseName)_\(lut.title)"
                    generatedCubeText = LUTParser.normalizeCubeFileTo33Text(url: lut.fileURL, title: cubeTitle)
                } else {
                    cubeTitle = "\(clip.baseName)_\(colorProfile.shortLabel)_to_Rec709"
                    generatedCubeText = LogProfiles.generateGammaAssistCube33Text(
                        profile: colorProfile,
                        constants: logConst,
                        title: cubeTitle
                    )
                }
                if let cubeText = generatedCubeText {
                    lut33Zlib = LUTParser.compressUTF8(cubeText)
                }
            }
        }

        let embedLabel = shouldEmbedLUT ? embedLUTMode.shortLabel : "Off"
        let exposureSummary = "\(outputDimensions.width)x\(outputDimensions.height) @ \(fpsStr)fps | ISO \(curISO) | Shutter \(formattedShutterReadout) | WB \(curWB)K Tint \(curTint)"
        let fullComment = "Codec: \(codecDetail) | Color Space: \(colorSpaceDetail) | Gamma: \(gammaDetail) | LUT: \(lutDesc) | EmbedLUT: \(embedLabel) | Lens: \(lensDetail) | \(exposureSummary) | EIS: \(gyroEISLevel.label) | GCSV: \(willLogGCSV ? "Yes" : "No") | Mic: \(activeAudioInputName)"

        let meta = VideoFileMetadata(
            title: "\(clip.baseName) — \(captureMode.displayTitle)",
            codecDetail: codecDetail,
            colorSpaceDetail: colorSpaceDetail,
            gammaDetail: gammaDetail,
            lensDetail: lensDetail,
            exposureSummary: exposureSummary,
            fullComment: fullComment,
            embeddedMetaLUTJSON: metaLUTJSON,
            embeddedLUT33Zlib: lut33Zlib
        )
        return (meta, generatedCubeText)
    }

    private func startRecordingTimer() {
        recordingTimer?.invalidate()
        recordingTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let segmentElapsed = self.recordingStartDate.map { Date().timeIntervalSince($0) } ?? 0
                let total = self.accumulatedRecordedSeconds + segmentElapsed
                self.recordingDuration = total
                self.storageSummary = self.clipStore.storageSummary(bitrateMbps: self.bitrateMbps)

                if self.autoDimOLEDAfterSeconds > 0,
                   !self.isRecordingPaused,
                   !self.isOLEDDimmed,
                   segmentElapsed >= Double(self.autoDimOLEDAfterSeconds) {
                    self.isOLEDDimmed = true
                }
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
        // A13 Thermal Guardrail: use .accurate ANE tracking normally; drop to .fast under HOT/CRIT load
        subjectTracker.setPreferAccurate(!(recordPriorityThrottle && thermalLevel.shouldThrottle))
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
        let sec = (manualParams.isShutterLocked || manualParams.isExposureManual) ? manualParams.shutterSeconds : liveShutterSeconds
        guard sec > 0, sec.isFinite else { return "--" }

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

    static var appShortVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.6.3"
    }

    static var appBuildNumber: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "22"
    }

    static var appVersionDisplay: String {
        "v\(appShortVersion) (Build \(appBuildNumber))"
    }

    static func formatStorageDuration(_ duration: TimeInterval) -> String {
        let total = max(0, Int(duration))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        return String(format: "%d:%02d:%02d", hours, minutes, seconds)
    }
}

// MARK: - NSObject Proxy for CADisplayLink (Zero Retain Cycle)

private final class ZoomDisplayLinkProxy: NSObject {
    private let onTick: () -> Void

    init(onTick: @escaping () -> Void) {
        self.onTick = onTick
    }

    @objc func onDisplayLinkTick() {
        onTick()
    }
}
