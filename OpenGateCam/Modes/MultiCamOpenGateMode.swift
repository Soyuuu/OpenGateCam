import AVFoundation
import CoreMedia
import Foundation
import SwiftUI
import UIKit
import VideoToolbox

// MARK: - Multi-Cam Lens Pair Presets (iPhone 11 Pro A13 AVCaptureMultiCamSession)

enum MultiCamPairOption: String, CaseIterable, Identifiable, Sendable {
    case wideAndTele
    case wideAndUltraWide
    case backAndFront

    var id: String { rawValue }

    var label: String {
        switch self {
        case .wideAndTele: return "26mm + 52mm (Wide + Tele)"
        case .wideAndUltraWide: return "26mm + 13mm (Wide + UW)"
        case .backAndFront: return "26mm + Front (Back + Selfie)"
        }
    }

    var shortLabel: String {
        switch self {
        case .wideAndTele: return "26+52mm"
        case .wideAndUltraWide: return "26+13mm"
        case .backAndFront: return "Back+Front"
        }
    }

    var camAType: (AVCaptureDevice.DeviceType, AVCaptureDevice.Position, String) {
        (.builtInWideAngleCamera, .back, "CAM A • 26mm")
    }

    var camBType: (AVCaptureDevice.DeviceType, AVCaptureDevice.Position, String) {
        switch self {
        case .wideAndTele: return (.builtInTelephotoCamera, .back, "CAM B • 52mm")
        case .wideAndUltraWide: return (.builtInUltraWideCamera, .back, "CAM B • 13mm")
        case .backAndFront: return (.builtInWideAngleCamera, .front, "CAM B • Front")
        }
    }
}

// MARK: - Multi-Cam Aspect Ratio & Auto-Stabilization Mode

enum MultiCamAspectOption: String, CaseIterable, Identifiable, Sendable {
    case openGate4by3   // 1440×1080 (4:3 Open Gate) — ISP Stab Off (full sensor readout)
    case widescreen16x9 // 1920×1080 (16:9) — ISP Stab Auto ON (.standard)

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .openGate4by3: return "4:3 OG"
        case .widescreen16x9: return "16:9 STAB"
        }
    }

    var outputWidth: Int {
        switch self {
        case .openGate4by3: return 1440
        case .widescreen16x9: return 1920
        }
    }

    var outputHeight: Int { 1080 }

    var aspectRatio: CGFloat {
        switch self {
        case .openGate4by3: return 4.0 / 3.0
        case .widescreen16x9: return 16.0 / 9.0
        }
    }

    var averageBitRate: Int {
        switch self {
        case .openGate4by3: return 22_000_000
        case .widescreen16x9: return 24_000_000
        }
    }
}

// MARK: - Multi-Cam Viewport Layout Mode (Side-by-Side Default <-> PiP)

enum MultiCamLayoutMode: String, CaseIterable, Identifiable, Sendable {
    case sideBySide // Default: Cam A left, Cam B right
    case pip        // Cam A full viewport, Cam B floating draggable PiP

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .sideBySide: return "SPLIT"
        case .pip: return "PiP"
        }
    }

    var iconName: String {
        switch self {
        case .sideBySide: return "rectangle.split.2x1"
        case .pip: return "pip.fill"
        }
    }
}

// MARK: - Multi-Cam White Balance Mode

enum MultiCamWBMode: String, CaseIterable, Identifiable, Sendable {
    case syncAuto   // Cam A auto WB, Cam B continuously mirrors Cam A's exact Kelvin & Tint
    case k3200
    case k4500
    case k5600
    case k6500

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .syncAuto: return "WB SYNC"
        case .k3200: return "3200K"
        case .k4500: return "4500K"
        case .k5600: return "5600K"
        case .k6500: return "6500K"
        }
    }

    var fixedKelvin: Float? {
        switch self {
        case .syncAuto: return nil
        case .k3200: return 3200
        case .k4500: return 4500
        case .k5600: return 5600
        case .k6500: return 6500
        }
    }
}

// MARK: - Multi-Cam Engine (4:3 Open Gate + 16:9 Auto-Stabilizer + Directional Dual-File Audio + Auto AE/EV)

final class MultiCamOpenGateEngine: NSObject, ObservableObject {
    @Published var selectedPair: MultiCamPairOption = .wideAndTele
    @Published var aspectOption: MultiCamAspectOption = .openGate4by3
    @Published var layoutMode: MultiCamLayoutMode = .sideBySide // Default: Kanan-Kiri
    @Published var isPiPSwapped: Bool = false
    @Published var targetFPS: Double = 24.0
    @Published var wbMode: MultiCamWBMode = .syncAuto
    @Published var liveSyncedKelvin: Int = 5000
    @Published var evBias: Float = 0.0
    @Published var activeStabLabel: String = "STAB OFF"
    @Published var audioRouteLabel: String = "MIC READY"
    @Published var isRunning: Bool = false
    @Published var isRecording: Bool = false
    @Published var recordingDuration: TimeInterval = 0
    @Published var statusMessage: String = "Menyiapkan 2 lensa Multi-Cam..."
    @Published var errorMessage: String?

    let session = AVCaptureMultiCamSession()
    let previewLayerA = AVCaptureVideoPreviewLayer()
    let previewLayerB = AVCaptureVideoPreviewLayer()

    private let sessionQueue = DispatchQueue(label: "com.opengatecam.multicam.session", qos: .userInitiated)
    private let outputQueueA = DispatchQueue(label: "com.opengatecam.multicam.outA", qos: .userInteractive)
    private let outputQueueB = DispatchQueue(label: "com.opengatecam.multicam.outB", qos: .userInteractive)
    private let audioQueueA = DispatchQueue(label: "com.opengatecam.multicam.audioA", qos: .userInitiated)
    private let audioQueueB = DispatchQueue(label: "com.opengatecam.multicam.audioB", qos: .userInitiated)

    private var deviceA: AVCaptureDevice?
    private var deviceB: AVCaptureDevice?
    private var videoOutputA = AVCaptureVideoDataOutput()
    private var videoOutputB = AVCaptureVideoDataOutput()
    private var audioOutputA = AVCaptureAudioDataOutput()
    private var audioOutputB: AVCaptureAudioDataOutput?
    private var hasSeparateFrontAudio = false
    private var previewConnA: AVCaptureConnection?
    private var previewConnB: AVCaptureConnection?
    private var videoConnA: AVCaptureConnection?
    private var videoConnB: AVCaptureConnection?

    private let writerLock = NSLock()
    private var writerA: AVAssetWriter?
    private var videoInputA: AVAssetWriterInput?
    private var audioInputA: AVAssetWriterInput?
    private var startedA = false
    private var startPTSA: CMTime = .invalid

    private var writerB: AVAssetWriter?
    private var videoInputB: AVAssetWriterInput?
    private var audioInputB: AVAssetWriterInput?
    private var startedB = false
    private var startPTSB: CMTime = .invalid

    private var isWritingFlag = false
    private var recordingTimer: Timer?
    private var wbSyncTimer: Timer?
    private var recordingStartDate: Date?
    private var clipBaseName: String = ""
    private var orientationObserver: NSObjectProtocol?

    private let clipStore: ClipStore

    init(clipStore: ClipStore) {
        self.clipStore = clipStore
        super.init()
        session.automaticallyConfiguresApplicationAudioSession = false
        previewLayerA.setSessionWithNoConnection(session)
        previewLayerB.setSessionWithNoConnection(session)
        previewLayerA.videoGravity = .resizeAspect
        previewLayerB.videoGravity = .resizeAspect

        orientationObserver = NotificationCenter.default.addObserver(
            forName: UIDevice.orientationDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.applyCurrentOrientationsOnMain()
        }
    }

    deinit {
        if let obs = orientationObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func start() {
        guard AVCaptureMultiCamSession.isMultiCamSupported else {
            DispatchQueue.main.async {
                self.errorMessage = "Perangkat ini tidak mendukung Multi-Cam."
            }
            return
        }
        configureAndStart(pair: selectedPair, aspect: aspectOption, fps: targetFPS)
    }

    func stop(completion: (() -> Void)? = nil) {
        stopWBSyncTimer()
        if isRecording { stopRecording() }
        sessionQueue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion?() }
                return
            }
            if self.session.isRunning {
                self.session.stopRunning()
            }
            DispatchQueue.main.async {
                self.isRunning = false
                completion?()
            }
        }
    }

    func switchPair(_ pair: MultiCamPairOption) {
        guard !isRecording else { return }
        selectedPair = pair
        configureAndStart(pair: pair, aspect: aspectOption, fps: targetFPS)
    }

    func toggleAspectOption() {
        guard !isRecording else { return }
        let next: MultiCamAspectOption = (aspectOption == .openGate4by3) ? .widescreen16x9 : .openGate4by3
        aspectOption = next
        configureAndStart(pair: selectedPair, aspect: next, fps: targetFPS)
    }

    func toggleLayoutMode() {
        layoutMode = (layoutMode == .sideBySide) ? .pip : .sideBySide
        if layoutMode == .sideBySide {
            isPiPSwapped = false
        }
        DispatchQueue.main.async { [weak self] in
            self?.applyCurrentOrientationsOnMain()
        }
    }

    func togglePiPSwap() {
        guard layoutMode == .pip else { return }
        isPiPSwapped.toggle()
        DispatchQueue.main.async { [weak self] in
            self?.applyCurrentOrientationsOnMain()
        }
    }

    func switchFPS(_ fps: Double) {
        guard !isRecording else { return }
        targetFPS = fps
        configureAndStart(pair: selectedPair, aspect: aspectOption, fps: fps)
    }

    func selectWBMode(_ mode: MultiCamWBMode) {
        wbMode = mode
        applyWhiteBalancePolicy(mode: mode)
    }

    func cycleWBMode() {
        let all = MultiCamWBMode.allCases
        if let idx = all.firstIndex(of: wbMode) {
            selectWBMode(all[(idx + 1) % all.count])
        }
    }

    func stepEVBias(by delta: Float) {
        let next = min(max(((evBias + delta) * 2.0).rounded() / 2.0, -2.0), 2.0)
        setEVBias(next)
    }

    func setEVBias(_ value: Float) {
        let clamped = min(max(value, -2.0), 2.0)
        evBias = clamped
        sessionQueue.async { [weak self] in
            guard let self else { return }
            Self.applyEVBias(clamped, to: self.deviceA)
            Self.applyEVBias(clamped, to: self.deviceB)
        }
    }

    func tapToFocusAndExpose(isCamA: Bool, devicePoint: CGPoint) {
        let clampedPoint = CGPoint(
            x: min(max(devicePoint.x, 0.02), 0.98),
            y: min(max(devicePoint.y, 0.02), 0.98)
        )
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard let device = isCamA ? self.deviceA : self.deviceB else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }

                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = clampedPoint
                }
                if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                } else if device.isFocusModeSupported(.autoFocus) {
                    device.focusMode = .autoFocus
                }

                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = clampedPoint
                }
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                } else if device.isExposureModeSupported(.autoExpose) {
                    device.exposureMode = .autoExpose
                }
            } catch {}
        }
    }

    /// Re-applies exact landscape `videoRotationAngle` on Main Thread so iOS never resets preview layers to portrait (`-90°`).
    func applyCurrentOrientationsOnMain() {
        let orientation = Self.currentLandscapeOrientation()
        let isBFront = (selectedPair == .backAndFront)
        let angleA = CameraEngine.rotationAngle(for: orientation, isFront: false)
        let angleB = CameraEngine.rotationAngle(for: orientation, isFront: isBFront)

        if let pA = previewConnA, pA.isVideoRotationAngleSupported(angleA) {
            pA.videoRotationAngle = angleA
        }
        if let pB = previewConnB {
            if pB.isVideoRotationAngleSupported(angleB) {
                pB.videoRotationAngle = angleB
            }
            if pB.isVideoMirroringSupported {
                pB.automaticallyAdjustsVideoMirroring = false
                pB.isVideoMirrored = isBFront
            }
        }

        if !isRecording {
            sessionQueue.async { [weak self] in
                guard let self else { return }
                if let cA = self.videoConnA, cA.isVideoRotationAngleSupported(angleA) {
                    cA.videoRotationAngle = angleA
                }
                if let cB = self.videoConnB, cB.isVideoRotationAngleSupported(angleB) {
                    cB.videoRotationAngle = angleB
                }
            }
        }
    }

    private func configureAndStart(pair: MultiCamPairOption, aspect: MultiCamAspectOption, fps: Double) {
        let orientation = Self.currentLandscapeOrientation()
        let activeWB = wbMode
        let currentEV = evBias

        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning { self.session.stopRunning() }

            // Ensure shared AVAudioSession is active so Multi-Cam audio ports deliver live buffers!
            let avAudio = AVAudioSession.sharedInstance()
            do {
                try avAudio.setCategory(
                    .playAndRecord,
                    mode: .videoRecording,
                    options: [.allowBluetooth, .defaultToSpeaker]
                )
                try avAudio.setPreferredSampleRate(48_000)
                try avAudio.setActive(true)
            } catch {}

            self.session.beginConfiguration()
            for conn in self.session.connections { self.session.removeConnection(conn) }
            for out in self.session.outputs { self.session.removeOutput(out) }
            for inp in self.session.inputs { self.session.removeInput(inp) }

            let specA = pair.camAType
            let specB = pair.camBType

            guard let devA = AVCaptureDevice.default(specA.0, for: .video, position: specA.1),
                  let devB = AVCaptureDevice.default(specB.0, for: .video, position: specB.1),
                  let inputA = try? AVCaptureDeviceInput(device: devA),
                  let inputB = try? AVCaptureDeviceInput(device: devB),
                  self.session.canAddInput(inputA),
                  self.session.canAddInput(inputB) else {
                self.session.commitConfiguration()
                DispatchQueue.main.async {
                    self.errorMessage = "Gagal membuka pasangan lensa \(pair.label)."
                }
                return
            }

            self.deviceA = devA
            self.deviceB = devB

            self.session.addInputWithNoConnections(inputA)
            self.session.addInputWithNoConnections(inputB)

            // Configure format + explicitly enforce Continuous Auto Exposure & Auto Focus on BOTH lenses
            var dimA = Self.configureMultiCamFormat(
                for: devA,
                aspect: aspect,
                targetFPS: fps,
                preferredMaxWidth: aspect == .widescreen16x9 ? 1920 : 1440,
                evBias: currentEV
            )
            var dimB = Self.configureMultiCamFormat(
                for: devB,
                aspect: aspect,
                targetFPS: fps,
                preferredMaxWidth: aspect == .widescreen16x9 ? 1920 : 1440,
                evBias: currentEV
            )

            // Video Outputs
            let outA = AVCaptureVideoDataOutput()
            outA.alwaysDiscardsLateVideoFrames = true
            outA.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
            outA.setSampleBufferDelegate(self, queue: self.outputQueueA)

            let outB = AVCaptureVideoDataOutput()
            outB.alwaysDiscardsLateVideoFrames = true
            outB.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
            outB.setSampleBufferDelegate(self, queue: self.outputQueueB)

            guard self.session.canAddOutput(outA), self.session.canAddOutput(outB) else {
                self.session.commitConfiguration()
                DispatchQueue.main.async {
                    self.errorMessage = "Output video Multi-Cam tidak didukung."
                }
                return
            }
            self.session.addOutputWithNoConnections(outA)
            self.session.addOutputWithNoConnections(outB)
            self.videoOutputA = outA
            self.videoOutputB = outB

            let angleA = CameraEngine.rotationAngle(for: orientation, isFront: devA.position == .front)
            let angleB = CameraEngine.rotationAngle(for: orientation, isFront: devB.position == .front)

            var createdPrevA: AVCaptureConnection?
            var createdPrevB: AVCaptureConnection?
            var createdVideoConnA: AVCaptureConnection?
            var createdVideoConnB: AVCaptureConnection?

            if let portA = inputA.ports(for: .video, sourceDeviceType: devA.deviceType, sourceDevicePosition: devA.position).first {
                let connA = AVCaptureConnection(inputPorts: [portA], output: outA)
                if connA.isVideoRotationAngleSupported(angleA) { connA.videoRotationAngle = angleA }
                if self.session.canAddConnection(connA) {
                    self.session.addConnection(connA)
                    createdVideoConnA = connA
                }

                let pA = AVCaptureConnection(inputPort: portA, videoPreviewLayer: self.previewLayerA)
                if pA.isVideoRotationAngleSupported(angleA) { pA.videoRotationAngle = angleA }
                if self.session.canAddConnection(pA) {
                    self.session.addConnection(pA)
                    createdPrevA = pA
                }
            }

            if let portB = inputB.ports(for: .video, sourceDeviceType: devB.deviceType, sourceDevicePosition: devB.position).first {
                let connB = AVCaptureConnection(inputPorts: [portB], output: outB)
                if connB.isVideoRotationAngleSupported(angleB) { connB.videoRotationAngle = angleB }
                if connB.isVideoMirroringSupported { connB.isVideoMirrored = false }
                if self.session.canAddConnection(connB) {
                    self.session.addConnection(connB)
                    createdVideoConnB = connB
                }

                let pB = AVCaptureConnection(inputPort: portB, videoPreviewLayer: self.previewLayerB)
                if pB.isVideoRotationAngleSupported(angleB) { pB.videoRotationAngle = angleB }
                if self.session.canAddConnection(pB) {
                    self.session.addConnection(pB)
                    createdPrevB = pB
                }
            }

            self.videoConnA = createdVideoConnA
            self.videoConnB = createdVideoConnB

            // Auto-Stabilization in 16:9 with safe A13 hardwareCost / systemPressureCost guardrails
            var stabStatus = "STAB OFF"
            if aspect == .widescreen16x9 {
                let stabA = (createdVideoConnA?.isVideoStabilizationSupported == true)
                let stabB = (createdVideoConnB?.isVideoStabilizationSupported == true)
                if stabA { createdVideoConnA?.preferredVideoStabilizationMode = .standard }
                if stabB { createdVideoConnB?.preferredVideoStabilizationMode = .standard }

                // If 1080p + dual stabilization exceeds A13 Multi-Cam hardware budget, step down sensor input to 720p while keeping stabilization ON!
                if self.session.hardwareCost > 1.0 || self.session.systemPressureCost > 1.0 {
                    dimB = Self.configureMultiCamFormat(
                        for: devB,
                        aspect: .widescreen16x9,
                        targetFPS: fps,
                        preferredMaxWidth: 1280,
                        evBias: currentEV
                    )
                }
                if self.session.hardwareCost > 1.0 || self.session.systemPressureCost > 1.0 {
                    dimA = Self.configureMultiCamFormat(
                        for: devA,
                        aspect: .widescreen16x9,
                        targetFPS: fps,
                        preferredMaxWidth: 1280,
                        evBias: currentEV
                    )
                }
                if self.session.hardwareCost > 1.0 || self.session.systemPressureCost > 1.0 {
                    createdVideoConnB?.preferredVideoStabilizationMode = .off
                }
                if self.session.hardwareCost > 1.0 || self.session.systemPressureCost > 1.0 {
                    createdVideoConnA?.preferredVideoStabilizationMode = .off
                }

                let aOn = (createdVideoConnA?.preferredVideoStabilizationMode ?? .off) != .off
                let bOn = (createdVideoConnB?.preferredVideoStabilizationMode ?? .off) != .off
                if aOn && bOn {
                    stabStatus = "STAB A+B"
                } else if aOn {
                    stabStatus = "STAB A"
                } else if bOn {
                    stabStatus = "STAB B"
                } else {
                    stabStatus = "STAB OFF"
                }
            } else {
                createdVideoConnA?.preferredVideoStabilizationMode = .off
                createdVideoConnB?.preferredVideoStabilizationMode = .off
                stabStatus = "4:3 OG"
            }

            // Option A: Dedicated Multi-Cam Directional Audio (File A -> Back Mic, File B -> Front Mic or Mirror)
            self.audioOutputB = nil
            self.hasSeparateFrontAudio = false
            var audioLabel = "NO MIC"

            if let audioDev = AVCaptureDevice.default(for: .audio),
               let audioInput = try? AVCaptureDeviceInput(device: audioDev),
               self.session.canAddInput(audioInput) {
                self.session.addInputWithNoConnections(audioInput)

                let backPort = audioInput.ports(
                    for: .audio,
                    sourceDeviceType: .builtInMicrophone,
                    sourceDevicePosition: .back
                ).first
                let frontPort = audioInput.ports(
                    for: .audio,
                    sourceDeviceType: .builtInMicrophone,
                    sourceDevicePosition: .front
                ).first
                let fallbackPort = audioInput.ports(
                    for: .audio,
                    sourceDeviceType: audioDev.deviceType,
                    sourceDevicePosition: .unspecified
                ).first ?? audioInput.ports.first(where: { $0.mediaType == .audio })

                if let portA = backPort ?? fallbackPort {
                    let aOutA = AVCaptureAudioDataOutput()
                    aOutA.setSampleBufferDelegate(self, queue: self.audioQueueA)
                    if self.session.canAddOutput(aOutA) {
                        self.session.addOutputWithNoConnections(aOutA)
                        let aConnA = AVCaptureConnection(inputPorts: [portA], output: aOutA)
                        if self.session.canAddConnection(aConnA) {
                            self.session.addConnection(aConnA)
                            self.audioOutputA = aOutA
                            audioLabel = (backPort != nil) ? "MIC: BACK (A+B)" : "MIC: AUTO (A+B)"
                        }
                    }

                    // For Back + Front pair, give Cam B its own directional Front mic track!
                    if pair == .backAndFront, let portB = frontPort, portB !== portA {
                        let aOutB = AVCaptureAudioDataOutput()
                        aOutB.setSampleBufferDelegate(self, queue: self.audioQueueB)
                        if self.session.canAddOutput(aOutB) {
                            self.session.addOutputWithNoConnections(aOutB)
                            let aConnB = AVCaptureConnection(inputPorts: [portB], output: aOutB)
                            if self.session.canAddConnection(aConnB) {
                                self.session.addConnection(aConnB)
                                self.audioOutputB = aOutB
                                self.hasSeparateFrontAudio = true
                                audioLabel = "MIC A:BACK • B:FRONT"
                            }
                        }
                    }
                }
            }

            self.session.commitConfiguration()
            self.session.startRunning()

            let finalDimA = dimA
            let finalDimB = dimB
            let finalStab = stabStatus
            let finalAudio = audioLabel
            DispatchQueue.main.async {
                self.previewConnA = createdPrevA
                self.previewConnB = createdPrevB
                self.applyCurrentOrientationsOnMain()
                self.activeStabLabel = finalStab
                self.audioRouteLabel = finalAudio
                self.errorMessage = nil
                self.isRunning = self.session.isRunning
                self.statusMessage = "\(aspect.shortLabel) • \(finalStab) • \(finalAudio) • A:\(finalDimA.width)×\(finalDimA.height) B:\(finalDimB.width)×\(finalDimB.height)"
                self.applyWhiteBalancePolicy(mode: activeWB)
                self.startWBSyncTimer()
            }
        }
    }

    // MARK: - Live White Balance Sync & Lock (Cam A <-> Cam B Identical Kelvin & Tint)

    private func startWBSyncTimer() {
        stopWBSyncTimer()
        wbSyncTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            guard let self, self.isRunning, !self.isRecording, self.wbMode == .syncAuto else { return }
            self.syncCamBToCamAWhiteBalance()
        }
    }

    private func stopWBSyncTimer() {
        wbSyncTimer?.invalidate()
        wbSyncTimer = nil
    }

    private func applyWhiteBalancePolicy(mode: MultiCamWBMode) {
        sessionQueue.async { [weak self] in
            guard let self, let devA = self.deviceA, let devB = self.deviceB else { return }
            if let fixedK = mode.fixedKelvin {
                Self.lockDeviceWB(devA, kelvin: fixedK, tint: 0)
                Self.lockDeviceWB(devB, kelvin: fixedK, tint: 0)
                DispatchQueue.main.async {
                    self.liveSyncedKelvin = Int(fixedK)
                }
            } else {
                // Cam A runs AWB, Cam B mirrors Cam A's live Kelvin + Tint!
                do {
                    try devA.lockForConfiguration()
                    if devA.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                        devA.whiteBalanceMode = .continuousAutoWhiteBalance
                    }
                    devA.unlockForConfiguration()
                } catch {}
                let wbA = ManualControls.kelvinAndTint(from: devA)
                Self.lockDeviceWB(devB, kelvin: wbA.kelvin, tint: wbA.tint)
                DispatchQueue.main.async {
                    self.liveSyncedKelvin = Int(wbA.kelvin.rounded())
                }
            }
        }
    }

    private func syncCamBToCamAWhiteBalance() {
        sessionQueue.async { [weak self] in
            guard let self, let devA = self.deviceA, let devB = self.deviceB else { return }
            let wbA = ManualControls.kelvinAndTint(from: devA)
            Self.lockDeviceWB(devB, kelvin: wbA.kelvin, tint: wbA.tint)
            DispatchQueue.main.async {
                self.liveSyncedKelvin = Int(wbA.kelvin.rounded())
            }
        }
    }

    private func lockBothWBsForRecording() {
        sessionQueue.async { [weak self] in
            guard let self, let devA = self.deviceA, let devB = self.deviceB else { return }
            let wbA = ManualControls.kelvinAndTint(from: devA)
            Self.lockDeviceWB(devA, kelvin: wbA.kelvin, tint: wbA.tint)
            Self.lockDeviceWB(devB, kelvin: wbA.kelvin, tint: wbA.tint)
        }
    }

    private static func lockDeviceWB(_ device: AVCaptureDevice, kelvin: Float, tint: Float) {
        guard device.isWhiteBalanceModeSupported(.locked) else { return }
        let tempAndTint = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(
            temperature: min(max(kelvin, 2000), 10000),
            tint: min(max(tint, -150), 150)
        )
        let rawGains = device.deviceWhiteBalanceGains(for: tempAndTint)
        let maxG = max(1.0, device.maxWhiteBalanceGain - 0.001)
        let clamped = AVCaptureDevice.WhiteBalanceGains(
            redGain: min(max(rawGains.redGain, 1.0), maxG),
            greenGain: min(max(rawGains.greenGain, 1.0), maxG),
            blueGain: min(max(rawGains.blueGain, 1.0), maxG)
        )
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            device.setWhiteBalanceModeLocked(with: clamped, completionHandler: nil)
        } catch {}
    }

    private static func applyEVBias(_ evBias: Float, to device: AVCaptureDevice?) {
        guard let device else { return }
        let clamped = min(max(evBias, device.minExposureTargetBias), device.maxExposureTargetBias)
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            device.setExposureTargetBias(clamped, completionHandler: nil)
        } catch {}
    }

    private static func configureMultiCamFormat(
        for device: AVCaptureDevice,
        aspect: MultiCamAspectOption,
        targetFPS: Double,
        preferredMaxWidth: Int,
        evBias: Float
    ) -> CMVideoDimensions {
        let multiCamFormats = device.formats.filter { $0.isMultiCamSupported }
        let targetAspect = Double(aspect.aspectRatio)
        let matchingAspect = multiCamFormats.filter { fmt in
            let d = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
            guard d.height > 0 else { return false }
            let ratio = Double(d.width) / Double(d.height)
            return abs(ratio - targetAspect) < 0.04
        }

        let pool = matchingAspect.isEmpty ? multiCamFormats : matchingAspect
        // Prefer formats <= preferredMaxWidth, closest to preferredMaxWidth, supporting targetFPS
        let fpsFiltered = pool.filter { fmt in
            fmt.videoSupportedFrameRateRanges.contains { $0.maxFrameRate + 0.5 >= targetFPS }
        }
        let candidates = fpsFiltered.isEmpty ? pool : fpsFiltered
        let capped = candidates.filter { Int(CMVideoFormatDescriptionGetDimensions($0.formatDescription).width) <= preferredMaxWidth }
        let rankedPool = capped.isEmpty ? candidates : capped

        let chosen = rankedPool.sorted { lhs, rhs in
            let dl = CMVideoFormatDescriptionGetDimensions(lhs.formatDescription)
            let dr = CMVideoFormatDescriptionGetDimensions(rhs.formatDescription)
            return abs(Int(dl.width) - preferredMaxWidth) < abs(Int(dr.width) - preferredMaxWidth)
        }.first

        var resultDims = CMVideoDimensions(width: Int32(aspect.outputWidth), height: Int32(aspect.outputHeight))
        if let format = chosen {
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                device.activeFormat = format
                device.automaticallyAdjustsVideoHDREnabled = false
                if format.isVideoHDRSupported { device.isVideoHDREnabled = false }

                // Explicitly restore Continuous Auto Exposure & Continuous Auto Focus so neither lens stays stuck!
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
                let clampedEV = min(max(evBias, device.minExposureTargetBias), device.maxExposureTargetBias)
                device.setExposureTargetBias(clampedEV, completionHandler: nil)

                if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }

                let (dur, _) = FormatCatalog.clampedFrameDuration(for: targetFPS, in: format)
                device.activeVideoMinFrameDuration = dur
                device.activeVideoMaxFrameDuration = dur
                resultDims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            } catch {}
        }
        return resultDims
    }

    private static func currentLandscapeOrientation() -> UIInterfaceOrientation {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        return scene?.interfaceOrientation ?? .landscapeRight
    }

    // MARK: - Simultaneous Dual-File Recording (Both _A.mov & _B.mov Have Audio!)

    func toggleRecording() {
        if isRecording { stopRecording() } else { startRecording() }
    }

    private func startRecording() {
        guard isRunning, !isRecording else { return }

        // Lock both cameras to identical synced WB during recording so neither lens drifts mid-take!
        lockBothWBsForRecording()

        let activeAspect = aspectOption
        let base = clipStore.allocateNextClip(container: .mov).baseName
        clipBaseName = base
        let urlA = clipStore.clipsDirectoryURL.appendingPathComponent("\(base)_A.mov")
        let urlB = clipStore.clipsDirectoryURL.appendingPathComponent("\(base)_B.mov")
        try? FileManager.default.removeItem(at: urlA)
        try? FileManager.default.removeItem(at: urlB)

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: activeAspect.outputWidth,
            AVVideoHeightKey: activeAspect.outputHeight,
            AVVideoScalingModeKey: AVVideoScalingModeResizeAspectFill,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: activeAspect.averageBitRate,
                AVVideoExpectedSourceFrameRateKey: targetFPS,
                AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main_AutoLevel as String
            ]
        ]

        let fallbackAudioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000.0,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 128_000
        ]

        let audioSettingsA = (audioOutputA.recommendedAudioSettingsForAssetWriter(writingTo: .mov) as? [String: Any])
            ?? fallbackAudioSettings
        let audioSettingsB: [String: Any]
        if hasSeparateFrontAudio,
           let recB = audioOutputB?.recommendedAudioSettingsForAssetWriter(writingTo: .mov) as? [String: Any] {
            audioSettingsB = recB
        } else {
            audioSettingsB = audioSettingsA
        }

        do {
            let wA = try AVAssetWriter(outputURL: urlA, fileType: .mov)
            wA.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)
            let vInA = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            vInA.expectsMediaDataInRealTime = true
            let aInA = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettingsA)
            aInA.expectsMediaDataInRealTime = true
            if wA.canAdd(vInA) { wA.add(vInA) }
            if wA.canAdd(aInA) { wA.add(aInA) }

            let wB = try AVAssetWriter(outputURL: urlB, fileType: .mov)
            wB.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)
            let vInB = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            vInB.expectsMediaDataInRealTime = true
            let aInB = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettingsB)
            aInB.expectsMediaDataInRealTime = true
            if wB.canAdd(vInB) { wB.add(vInB) }
            if wB.canAdd(aInB) { wB.add(aInB) }

            guard wA.startWriting(), wB.startWriting() else {
                errorMessage = "Gagal memulai dual AVAssetWriter."
                return
            }

            writerLock.lock()
            writerA = wA; videoInputA = vInA; audioInputA = aInA; startedA = false; startPTSA = .invalid
            writerB = wB; videoInputB = vInB; audioInputB = aInB; startedB = false; startPTSB = .invalid
            isWritingFlag = true
            writerLock.unlock()

            isRecording = true
            recordingDuration = 0
            recordingStartDate = Date()
            statusMessage = "REC \(activeAspect.outputWidth)×\(activeAspect.outputHeight): \(base)_A & _B (\(audioRouteLabel))"
            recordingTimer?.invalidate()
            recordingTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                guard let self, let start = self.recordingStartDate else { return }
                self.recordingDuration = Date().timeIntervalSince(start)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func stopRecording() {
        guard isRecording else { return }
        recordingTimer?.invalidate()
        recordingTimer = nil
        recordingStartDate = nil
        isRecording = false

        // Restore live WB sync policy after take finishes
        applyWhiteBalancePolicy(mode: wbMode)

        writerLock.lock()
        isWritingFlag = false
        let wA = writerA; let vA = videoInputA; let aA = audioInputA; let didA = startedA
        let wB = writerB; let vB = videoInputB; let aB = audioInputB; let didB = startedB
        writerA = nil; videoInputA = nil; audioInputA = nil; startedA = false; startPTSA = .invalid
        writerB = nil; videoInputB = nil; audioInputB = nil; startedB = false; startPTSB = .invalid
        writerLock.unlock()

        let group = DispatchGroup()
        if let wA, didA {
            vA?.markAsFinished()
            aA?.markAsFinished()
            group.enter()
            wA.finishWriting { group.leave() }
        } else {
            wA?.cancelWriting()
        }

        if let wB, didB {
            vB?.markAsFinished()
            aB?.markAsFinished()
            group.enter()
            wB.finishWriting { group.leave() }
        } else {
            wB?.cancelWriting()
        }

        let base = clipBaseName
        let aspectLabel = aspectOption.shortLabel
        group.notify(queue: .main) { [weak self] in
            self?.recordingDuration = 0
            self?.statusMessage = "Tersimpan + Audio: \(base)_A.mov & \(base)_B.mov (\(aspectLabel))"
        }
    }
}

extension MultiCamOpenGateEngine: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        writerLock.lock()
        defer { writerLock.unlock() }
        guard isWritingFlag else { return }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid else { return }

        if output === videoOutputA, let wA = writerA, let vA = videoInputA, wA.status == .writing {
            if !startedA {
                wA.startSession(atSourceTime: pts)
                startedA = true
                startPTSA = pts
            }
            if vA.isReadyForMoreMediaData {
                vA.append(sampleBuffer)
            }
        } else if output === videoOutputB, let wB = writerB, let vB = videoInputB, wB.status == .writing {
            if !startedB {
                wB.startSession(atSourceTime: pts)
                startedB = true
                startPTSB = pts
            }
            if vB.isReadyForMoreMediaData {
                vB.append(sampleBuffer)
            }
        } else if output === audioOutputA {
            // Write Back/Auto audio to File A
            if startedA,
               startPTSA.isValid,
               CMTimeCompare(pts, startPTSA) >= 0,
               let wA = writerA,
               let aA = audioInputA,
               wA.status == .writing,
               aA.isReadyForMoreMediaData {
                aA.append(sampleBuffer)
            }
            // When Cam B does NOT have a separate front mic (e.g. 26+52mm / 26+13mm / External mic), mirror audio into File B too!
            if !hasSeparateFrontAudio,
               startedB,
               startPTSB.isValid,
               CMTimeCompare(pts, startPTSB) >= 0,
               let wB = writerB,
               let aB = audioInputB,
               wB.status == .writing,
               aB.isReadyForMoreMediaData {
                aB.append(sampleBuffer)
            }
        } else if let outB = audioOutputB, output === outB {
            // Write dedicated Front mic audio to File B (Back + Front mode)
            if startedB,
               startPTSB.isValid,
               CMTimeCompare(pts, startPTSB) >= 0,
               let wB = writerB,
               let aB = audioInputB,
               wB.status == .writing,
               aB.isReadyForMoreMediaData {
                aB.append(sampleBuffer)
            }
        }
    }
}

// MARK: - Preview Layer SwiftUI Wrapper (Safe Re-Attach Across Split <-> PiP + Accurate Tap-to-Focus/Expose)

struct PreviewLayerHostView: UIViewRepresentable {
    let previewLayer: AVCaptureVideoPreviewLayer
    var onLayout: (() -> Void)? = nil
    var onTapDevicePoint: ((CGPoint, CGPoint) -> Void)? = nil

    func makeUIView(context: Context) -> LayerContainerView {
        let view = LayerContainerView()
        view.backgroundColor = .black
        view.attach(layer: previewLayer)
        view.onLayout = onLayout
        view.onTapDevicePoint = onTapDevicePoint
        return view
    }

    func updateUIView(_ uiView: LayerContainerView, context: Context) {
        uiView.onLayout = onLayout
        uiView.onTapDevicePoint = onTapDevicePoint
        uiView.attach(layer: previewLayer)
        uiView.setNeedsLayout()
    }

    final class LayerContainerView: UIView {
        weak var hostedLayer: AVCaptureVideoPreviewLayer?
        var onLayout: (() -> Void)?
        var onTapDevicePoint: ((CGPoint, CGPoint) -> Void)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
            addGestureRecognizer(tap)
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func attach(layer target: AVCaptureVideoPreviewLayer) {
            hostedLayer = target
            if target.superlayer !== self.layer {
                target.removeFromSuperlayer()
                self.layer.addSublayer(target)
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            target.frame = bounds
            CATransaction.commit()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hostedLayer?.frame = bounds
            CATransaction.commit()
            onLayout?()
        }

        @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard let hosted = hostedLayer, bounds.width > 1, bounds.height > 1 else { return }
            let loc = recognizer.location(in: self)
            let devicePt = hosted.captureDevicePointConverted(fromLayerPoint: loc)
            onTapDevicePoint?(devicePt, loc)
        }
    }
}

// MARK: - Multi-Cam Pro View (Split Default <-> Draggable PiP, 4:3 OG <-> 16:9 Auto-Stab, Auto AE + EV + Tap Focus)

struct MultiCamOpenGateView: View {
    @StateObject private var engine: MultiCamOpenGateEngine
    let onClose: () -> Void

    @State private var pipOffset: CGSize = .zero
    @State private var pipDragStart: CGSize = .zero
    @State private var focusReticleA: CGPoint?
    @State private var focusReticleB: CGPoint?
    @State private var focusHideTaskA: Task<Void, Never>?
    @State private var focusHideTaskB: Task<Void, Never>?

    init(clipStore: ClipStore, onClose: @escaping () -> Void) {
        _engine = StateObject(wrappedValue: MultiCamOpenGateEngine(clipStore: clipStore))
        self.onClose = onClose
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 6) {
                topBar
                viewportArea
                bottomBar
            }
        }
        .onAppear { engine.start() }
        .onDisappear { engine.stop() }
    }

    // MARK: - Top Control Bar

    private var topBar: some View {
        HStack(spacing: 6) {
            Button {
                engine.stop {
                    onClose()
                }
            } label: {
                Label("Back", systemImage: "chevron.left")
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.14))
                    .clipShape(Capsule())
            }
            .disabled(engine.isRecording)

            // Pair Switcher (26+52mm / 26+13mm / Back+Front)
            HStack(spacing: 3) {
                ForEach(MultiCamPairOption.allCases) { pair in
                    Button {
                        engine.switchPair(pair)
                    } label: {
                        Text(pair.shortLabel)
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundColor(engine.selectedPair == pair ? .black : .white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 5)
                            .background(engine.selectedPair == pair ? Color.cyan : Color.white.opacity(0.12))
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                    }
                    .disabled(engine.isRecording)
                }
            }

            Spacer(minLength: 4)

            // Aspect + Auto-Stabilizer Switcher (4:3 OG <-> 16:9 STAB)
            Button {
                engine.toggleAspectOption()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: engine.aspectOption == .widescreen16x9 ? "hand.raised.fill" : "aspectratio")
                        .font(.system(size: 9, weight: .bold))
                    Text(engine.aspectOption.shortLabel)
                        .font(.system(size: 9, weight: .heavy, design: .monospaced))
                }
                .foregroundColor(engine.aspectOption == .widescreen16x9 ? .black : .white)
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
                .background(engine.aspectOption == .widescreen16x9 ? Color.green : Color.orange.opacity(0.85))
                .clipShape(RoundedRectangle(cornerRadius: 5))
            }
            .disabled(engine.isRecording)

            // Layout Switcher (Default: SPLIT Kanan-Kiri <-> PiP)
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    pipOffset = .zero
                    pipDragStart = .zero
                    engine.toggleLayoutMode()
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: engine.layoutMode.iconName)
                        .font(.system(size: 9.5, weight: .bold))
                    Text(engine.layoutMode.shortLabel)
                        .font(.system(size: 9, weight: .heavy, design: .monospaced))
                }
                .foregroundColor(engine.layoutMode == .pip ? .black : .white)
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
                .background(engine.layoutMode == .pip ? Color.cyan : Color.white.opacity(0.16))
                .clipShape(RoundedRectangle(cornerRadius: 5))
            }

            // Shared EV Bias Control (-2.0 .. +2.0)
            HStack(spacing: 2) {
                Button {
                    engine.stepEVBias(by: -0.5)
                } label: {
                    Text("−")
                        .font(.system(size: 11, weight: .heavy, design: .monospaced))
                        .foregroundColor(.white)
                        .frame(width: 20, height: 22)
                        .background(Color.white.opacity(0.14))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                Text(String(format: "EV %+.1f", engine.evBias))
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .foregroundColor(abs(engine.evBias) > 0.05 ? .yellow : .white)
                    .frame(minWidth: 44)
                Button {
                    engine.stepEVBias(by: 0.5)
                } label: {
                    Text("+")
                        .font(.system(size: 11, weight: .heavy, design: .monospaced))
                        .foregroundColor(.white)
                        .frame(width: 20, height: 22)
                        .background(Color.white.opacity(0.14))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
            }
            .padding(.horizontal, 3)
            .padding(.vertical, 2)
            .background(Color.white.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 5))

            // Synced WB Selector
            Button {
                engine.cycleWBMode()
            } label: {
                Text(engine.wbMode == .syncAuto ? "WB \(engine.liveSyncedKelvin)K" : engine.wbMode.shortLabel)
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundColor(.black)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 5)
                    .background(Color.yellow)
                    .clipShape(RoundedRectangle(cornerRadius: 5))
            }
            .disabled(engine.isRecording)

            // 24 / 30 FPS Toggle
            Button {
                engine.switchFPS(engine.targetFPS < 27 ? 30.0 : 24.0)
            } label: {
                Text("\(Int(engine.targetFPS))P")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundColor(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 5)
                    .background(Color.blue)
                    .clipShape(RoundedRectangle(cornerRadius: 5))
            }
            .disabled(engine.isRecording)
        }
        .padding(.horizontal, 10)
        .padding(.top, 5)
    }

    // MARK: - Viewport Area (Side-by-Side Default OR Draggable PiP)

    private var viewportArea: some View {
        GeometryReader { geo in
            if engine.layoutMode == .sideBySide {
                HStack(spacing: 8) {
                    camPane(isCamA: true, isPiP: false)
                    camPane(isCamA: false, isPiP: false)
                }
                .padding(.horizontal, 10)
            } else {
                let mainIsA = !engine.isPiPSwapped
                let pipWidth = min(max(geo.size.width * 0.30, 180), 270)
                let pipHeight = pipWidth / engine.aspectOption.aspectRatio

                ZStack(alignment: .bottomTrailing) {
                    // Full-Screen Main Camera
                    camPane(isCamA: mainIsA, isPiP: false)
                        .padding(.horizontal, 10)

                    // Floating Draggable PiP Camera (Cam B by default)
                    camPane(isCamA: !mainIsA, isPiP: true)
                        .frame(width: pipWidth, height: pipHeight)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(Color.white.opacity(0.65), lineWidth: 1.5)
                        )
                        .shadow(color: .black.opacity(0.65), radius: 8, x: 0, y: 3)
                        .padding(18)
                        .offset(pipOffset)
                        .gesture(
                            DragGesture()
                                .onChanged { value in
                                    let maxX = max(0, geo.size.width - pipWidth - 36)
                                    let maxY = max(0, geo.size.height - pipHeight - 36)
                                    let rawX = pipDragStart.width + value.translation.width
                                    let rawY = pipDragStart.height + value.translation.height
                                    pipOffset = CGSize(
                                        width: min(max(rawX, -maxX), 0),
                                        height: min(max(rawY, -maxY), 0)
                                    )
                                }
                                .onEnded { _ in
                                    pipDragStart = pipOffset
                                }
                        )
                }
            }
        }
    }

    private func camPane(isCamA: Bool, isPiP: Bool) -> some View {
        let layer = isCamA ? engine.previewLayerA : engine.previewLayerB
        let badgeText = isCamA ? engine.selectedPair.camAType.2 : engine.selectedPair.camBType.2
        let badgeColor: Color = isCamA ? .cyan : .orange
        let reticle = isCamA ? focusReticleA : focusReticleB

        return ZStack(alignment: .topLeading) {
            PreviewLayerHostView(
                previewLayer: layer,
                onLayout: {
                    engine.applyCurrentOrientationsOnMain()
                },
                onTapDevicePoint: { devPt, localPt in
                    engine.tapToFocusAndExpose(isCamA: isCamA, devicePoint: devPt)
                    showFocusReticle(isCamA: isCamA, at: localPt)
                }
            )
            .clipShape(RoundedRectangle(cornerRadius: isPiP ? 10 : 8))

            // Camera Badge + Optional Swap Button in PiP
            HStack {
                Text(badgeText)
                    .font(.system(size: isPiP ? 8.5 : 9.5, weight: .heavy, design: .monospaced))
                    .foregroundColor(.black)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2.5)
                    .background(badgeColor)
                    .clipShape(RoundedRectangle(cornerRadius: 4))

                Spacer()

                if isPiP {
                    Button {
                        engine.togglePiPSwap()
                    } label: {
                        Image(systemName: "arrow.left.arrow.right")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.white)
                            .padding(5)
                            .background(Color.black.opacity(0.65))
                            .clipShape(Circle())
                    }
                }
            }
            .padding(isPiP ? 6 : 8)

            // Tap-to-Focus / Auto-Exposure Reticle
            if let pt = reticle {
                RoundedRectangle(cornerRadius: 4)
                    .stroke(Color.yellow, lineWidth: 1.5)
                    .frame(width: isPiP ? 32 : 46, height: isPiP ? 32 : 46)
                    .position(pt)
                    .allowsHitTesting(false)
            }
        }
    }

    private func showFocusReticle(isCamA: Bool, at point: CGPoint) {
        if isCamA {
            focusReticleA = point
            focusHideTaskA?.cancel()
            focusHideTaskA = Task {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if !Task.isCancelled { focusReticleA = nil }
            }
        } else {
            focusReticleB = point
            focusHideTaskB?.cancel()
            focusHideTaskB = Task {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if !Task.isCancelled { focusReticleB = nil }
            }
        }
    }

    // MARK: - Bottom Bar

    private var bottomBar: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(engine.errorMessage ?? engine.statusMessage)
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(engine.errorMessage != nil ? .red : .white.opacity(0.85))
                    .lineLimit(1)
                Text("Tap preview untuk fokus & AE • File _A.mov & _B.mov direkam terpisah + audio")
                    .font(.system(size: 8.5, weight: .medium))
                    .foregroundColor(.white.opacity(0.5))
                    .lineLimit(1)
            }

            Spacer()

            Text(formatDuration(engine.recordingDuration))
                .font(.system(size: 16, weight: .bold, design: .monospaced))
                .foregroundColor(engine.isRecording ? .red : .white)

            Button {
                engine.toggleRecording()
            } label: {
                ZStack {
                    Circle().stroke(Color.white, lineWidth: 2.5).frame(width: 44, height: 44)
                    if engine.isRecording {
                        RoundedRectangle(cornerRadius: 4).fill(Color.red).frame(width: 18, height: 18)
                    } else {
                        Circle().fill(Color.red).frame(width: 32, height: 32)
                    }
                }
            }
            .disabled(!engine.isRunning)
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 6)
    }

    private func formatDuration(_ sec: TimeInterval) -> String {
        let total = max(0, Int(sec))
        return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }
}
