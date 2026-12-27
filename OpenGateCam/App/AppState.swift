import AVFoundation
import Combine
import CoreMedia
import Foundation
import SwiftUI
import UIKit

// MARK: - Supporting UI State Enums

enum CameraPermissionState: Equatable {
    case notDetermined
    case authorized
    case denied
}

enum ThermalStatusLevel: String {
    case nominal = "OK"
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

    var shouldThrottlePreview: Bool {
        self == .serious || self == .critical
    }
}

// MARK: - AppState (Single Source of Truth: UI <-> Engine)

@MainActor
final class AppState: ObservableObject {
    // Core Subsystems
    let cameraEngine = CameraEngine()
    let metalPipeline = MetalPipeline()
    let clipStore = ClipStore()
    let videoWriter = VideoWriter()

    // Camera & Format State
    @Published var availableLenses: [CameraLens] = CameraLens.allCases
    @Published var selectedLens: CameraLens = .wide
    @Published var captureMode: CaptureMode = .openGate4K
    @Published var useAlternateOpenGateSize: Bool = false
    @Published var targetFPS: Double = 24.0
    @Published var supportedFPSPresets: [Double] = [24.0, 25.0, 30.0]
    @Published var unlockedFormats: [CameraFormatOption] = []
    @Published var selectedUnlockedFormatID: Int?

    // Active Pipeline Readout
    @Published var activeCaptureDimensions = CMVideoDimensions(width: 4032, height: 3024)
    @Published var activeOutputDimensions = CMVideoDimensions(width: 4032, height: 3024)
    @Published var activeColorSpaceName: String = "P3 D65"
    @Published var activePixelFormatLabel: String = "420v"
    @Published var activeStabilizationLabel: String = "Off (Open Gate)"
    @Published var isOpenGateActive: Bool = true
    @Published var isSessionRunning: Bool = false
    @Published var isConfiguringCamera: Bool = false

    // Recording & Codec Settings
    @Published var codec: VideoCodecOption = .hevc8Bit
    @Published var container: VideoContainerOption = .mov
    @Published var bitrateMbps: Double = 80.0
    @Published var autoExportToPhotos: Bool = false

    // Live Recording State
    @Published var isRecording: Bool = false
    @Published var recordingDuration: TimeInterval = 0
    @Published var droppedFrameCount: Int = 0
    @Published var nextClipFileName: String = "CLIP_0001.mov"
    @Published var activeRecordingClipName: String?

    // Telemetry & Safety
    @Published var currentISO: Float = 0
    @Published var currentShutterText: String = "--"
    @Published var measuredFPS: Double = 0
    @Published var batteryLevel: Float = 1.0
    @Published var thermalLevel: ThermalStatusLevel = .nominal
    @Published var remainingStorageText: String = "--"
    @Published var previewPreferredFPS: Int = 60

    // Permissions & Banners
    @Published var permissionState: CameraPermissionState = .notDetermined
    @Published var statusBanner: String?
    @Published var errorBanner: String?

    private var recordingStartDate: Date?
    private var recordingTimer: Timer?
    private var bannerDismissTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private var hasBootstrapped = false

    init() {
        self.availableLenses = CameraEngine.discoverAvailableLenses()
        if !availableLenses.contains(selectedLens), let first = availableLenses.first {
            selectedLens = first
        }

        wireEngineCallbacks()
        observeDeviceMonitors()
        refreshClipAndStorageInfo()
    }

    // MARK: - Wiring

    private func wireEngineCallbacks() {
        let pipeline = self.metalPipeline
        let writer = self.videoWriter

        cameraEngine.onVideoSampleBuffer = { [weak self] sampleBuffer in
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

            pipeline.updatePreviewPixelBuffer(pixelBuffer)

            if writer.isRecording {
                let appended = writer.appendVideo(
                    sourcePixelBuffer: pixelBuffer,
                    presentationTime: pts,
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

        cameraEngine.onTelemetryUpdate = { [weak self] iso, shutterSeconds, fps in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.currentISO = iso
                self.currentShutterText = Self.formatShutter(shutterSeconds)
                self.measuredFPS = fps
            }
        }
    }

    private func observeDeviceMonitors() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        updateBatteryAndThermal()

        NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateBatteryAndThermal()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIDevice.batteryLevelDidChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateBatteryAndThermal()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.cameraEngine.updateInterfaceOrientation(self.currentInterfaceOrientation())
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
        case .authorized:
            videoGranted = true
        case .notDetermined:
            videoGranted = await AVCaptureDevice.requestAccess(for: .video)
        default:
            videoGranted = false
        }

        guard videoGranted else {
            permissionState = .denied
            return
        }

        // Request microphone permission for video audio track (non-blocking if denied)
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        }

        permissionState = .authorized
        startCameraSession()
    }

    func handleScenePhaseChange(_ phase: ScenePhase) {
        switch phase {
        case .active:
            UIApplication.shared.isIdleTimerDisabled = true
            if permissionState == .authorized {
                cameraEngine.resumeSessionIfConfigured()
                cameraEngine.updateInterfaceOrientation(currentInterfaceOrientation())
            }
            refreshClipAndStorageInfo()
        case .background:
            if isRecording {
                stopRecording()
            }
            cameraEngine.stopSession()
            UIApplication.shared.isIdleTimerDisabled = false
        default:
            break
        }
    }

    // MARK: - Camera Configuration Actions

    private func startCameraSession() {
        isConfiguringCamera = true
        errorBanner = nil

        cameraEngine.configureAndStart(
            lens: selectedLens,
            mode: captureMode,
            targetFPS: targetFPS,
            unlockedFormatID: selectedUnlockedFormatID,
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
        captureMode = snapshot.captureMode
        targetFPS = snapshot.actualFPS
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
        activeStabilizationLabel = snapshot.stabilizationLabel
        isOpenGateActive = snapshot.isOpenGate4by3
        refreshClipAndStorageInfo()
    }

    // MARK: - User Controls (Locked while Recording)

    func selectLens(_ lens: CameraLens) {
        guard !isRecording, lens != selectedLens, availableLenses.contains(lens) else { return }
        selectedLens = lens
        // Reset unlocked format ID because format indices are per-device
        selectedUnlockedFormatID = nil
        reconfigureCamera()
    }

    func selectCaptureMode(_ mode: CaptureMode) {
        guard !isRecording, mode != captureMode else { return }
        captureMode = mode
        bitrateMbps = mode.defaultBitrateMbps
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
        guard !isRecording, abs(fps - targetFPS) > 0.05 else { return }
        targetFPS = fps
        reconfigureCamera()
    }

    func selectUnlockedFormat(_ option: CameraFormatOption) {
        guard !isRecording else { return }
        captureMode = .allUnlocked
        selectedUnlockedFormatID = option.id
        if targetFPS > option.maxFPS {
            targetFPS = min(30.0, floor(option.maxFPS))
        }
        reconfigureCamera()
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

    // MARK: - Recording Control

    func toggleRecording() {
        if isRecording {
            stopRecording()
        } else {
            startRecording()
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

        let config = VideoWriterConfiguration(
            clip: clip,
            fileType: container.avFileType,
            width: Int(outDims.width),
            height: Int(outDims.height),
            codec: codec,
            bitrateMbps: bitrateMbps,
            targetFPS: targetFPS,
            useP3ColorProperties: activeColorSpaceName == "P3 D65",
            recommendedAudioSettings: cameraEngine.recommendedAudioSettings(for: container.avFileType)
        )

        do {
            cameraEngine.setRotationLocked(true)
            try videoWriter.start(configuration: config)
            isRecording = true
            droppedFrameCount = 0
            recordingDuration = 0
            recordingStartDate = Date()
            activeRecordingClipName = clip.fileName
            startRecordingTimer()
            refreshClipAndStorageInfo()
        } catch {
            cameraEngine.setRotationLocked(false)
            clipStore.removeEmptyClipIfNeeded(at: clip.videoURL)
            errorBanner = error.localizedDescription
            refreshClipAndStorageInfo()
        }
    }

    private func stopRecording() {
        guard isRecording else { return }

        stopRecordingTimer()
        isRecording = false
        let shouldExportPhotos = autoExportToPhotos

        videoWriter.finish { [weak self] result in
            guard let self else { return }
            self.cameraEngine.setRotationLocked(false)
            self.activeRecordingClipName = nil
            self.recordingDuration = 0
            self.refreshClipAndStorageInfo()

            switch result {
            case .success(let clip):
                self.showTemporaryStatus("Tersimpan: Clips/\(clip.fileName)")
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

    // MARK: - Timers & Formatting Helpers

    private func startRecordingTimer() {
        recordingTimer?.invalidate()
        recordingTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let start = self.recordingStartDate else { return }
                self.recordingDuration = Date().timeIntervalSince(start)
                self.refreshStorageEstimateOnly()
            }
        }
    }

    private func stopRecordingTimer() {
        recordingTimer?.invalidate()
        recordingTimer = nil
        recordingStartDate = nil
    }

    private func refreshClipAndStorageInfo() {
        let baseName = clipStore.peekNextClipBaseName()
        nextClipFileName = "\(baseName).\(container.fileExtension)"
        refreshStorageEstimateOnly()
    }

    private func refreshStorageEstimateOnly() {
        if let seconds = clipStore.estimatedRemainingDuration(bitrateMbps: bitrateMbps) {
            let totalMinutes = Int(seconds / 60)
            let hours = totalMinutes / 60
            let mins = totalMinutes % 60
            if hours > 0 {
                remainingStorageText = "\(hours)h \(mins)m"
            } else {
                remainingStorageText = "\(mins)m"
            }
        } else {
            remainingStorageText = "--"
        }
    }

    private func updateBatteryAndThermal() {
        let rawBattery = UIDevice.current.batteryLevel
        batteryLevel = rawBattery >= 0 ? rawBattery : 1.0

        let newThermal = ThermalStatusLevel(thermalState: ProcessInfo.processInfo.thermalState)
        thermalLevel = newThermal
        previewPreferredFPS = newThermal.shouldThrottlePreview ? 30 : 60
    }

    private func showTemporaryStatus(_ message: String) {
        statusBanner = message
        bannerDismissTask?.cancel()
        bannerDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled else { return }
            self?.statusBanner = nil
        }
    }

    private func currentInterfaceOrientation() -> UIInterfaceOrientation {
        let windowScene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first

        return windowScene?.interfaceOrientation ?? .landscapeRight
    }

    static func formatDuration(_ duration: TimeInterval) -> String {
        let totalSeconds = max(0, Int(duration))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        return String(format: "%02d:%02d:%02d", hours, minutes, seconds)
    }

    private static func formatShutter(_ seconds: Double) -> String {
        guard seconds > 0, seconds.isFinite else { return "--" }
        if seconds >= 0.5 {
            return String(format: "%.1fs", seconds)
        }
        let denom = max(1, Int((1.0 / seconds).rounded()))
        return "1/\(denom)"
    }
}
