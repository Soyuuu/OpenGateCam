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

// MARK: - Multi-Cam Open Gate 1440x1080 (4:3) Dual-File Engine

final class MultiCamOpenGateEngine: NSObject, ObservableObject {
    @Published var selectedPair: MultiCamPairOption = .wideAndTele
    @Published var targetFPS: Double = 24.0
    @Published var wbMode: MultiCamWBMode = .syncAuto
    @Published var liveSyncedKelvin: Int = 5000
    @Published var isRunning: Bool = false
    @Published var isRecording: Bool = false
    @Published var recordingDuration: TimeInterval = 0
    @Published var statusMessage: String = "Menyiapkan 2 lensa 1440×1080 (4:3)..."
    @Published var errorMessage: String?

    let session = AVCaptureMultiCamSession()
    let previewLayerA = AVCaptureVideoPreviewLayer()
    let previewLayerB = AVCaptureVideoPreviewLayer()

    private let sessionQueue = DispatchQueue(label: "com.opengatecam.multicam.session", qos: .userInitiated)
    private let outputQueueA = DispatchQueue(label: "com.opengatecam.multicam.outA", qos: .userInteractive)
    private let outputQueueB = DispatchQueue(label: "com.opengatecam.multicam.outB", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "com.opengatecam.multicam.audio", qos: .userInitiated)

    private var deviceA: AVCaptureDevice?
    private var deviceB: AVCaptureDevice?
    private var videoOutputA = AVCaptureVideoDataOutput()
    private var videoOutputB = AVCaptureVideoDataOutput()
    private var audioOutput = AVCaptureAudioDataOutput()
    private var previewConnA: AVCaptureConnection?
    private var previewConnB: AVCaptureConnection?
    private var videoConnA: AVCaptureConnection?
    private var videoConnB: AVCaptureConnection?

    private let writerLock = NSLock()
    private var writerA: AVAssetWriter?
    private var videoInputA: AVAssetWriterInput?
    private var audioInputA: AVAssetWriterInput?
    private var startedA = false

    private var writerB: AVAssetWriter?
    private var videoInputB: AVAssetWriterInput?
    private var startedB = false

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
        configureAndStart(pair: selectedPair, fps: targetFPS)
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
        configureAndStart(pair: pair, fps: targetFPS)
    }

    func switchFPS(_ fps: Double) {
        guard !isRecording else { return }
        targetFPS = fps
        configureAndStart(pair: selectedPair, fps: fps)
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

    private func configureAndStart(pair: MultiCamPairOption, fps: Double) {
        let orientation = Self.currentLandscapeOrientation()
        let activeWB = wbMode

        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning { self.session.stopRunning() }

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

            // Configure best 4:3 multi-cam supported format on both lenses
            let dimA = Self.configureMultiCam4by3Format(for: devA, targetFPS: fps)
            let dimB = Self.configureMultiCam4by3Format(for: devB, targetFPS: fps)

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

            if let portA = inputA.ports(for: .video, sourceDeviceType: devA.deviceType, sourceDevicePosition: devA.position).first {
                let connA = AVCaptureConnection(inputPorts: [portA], output: outA)
                if connA.isVideoRotationAngleSupported(angleA) { connA.videoRotationAngle = angleA }
                if self.session.canAddConnection(connA) {
                    self.session.addConnection(connA)
                    self.videoConnA = connA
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
                    self.videoConnB = connB
                }

                let pB = AVCaptureConnection(inputPort: portB, videoPreviewLayer: self.previewLayerB)
                if pB.isVideoRotationAngleSupported(angleB) { pB.videoRotationAngle = angleB }
                if self.session.canAddConnection(pB) {
                    self.session.addConnection(pB)
                    createdPrevB = pB
                }
            }

            // Audio Input + Output (attached to Cam A recording)
            if let audioDev = AVCaptureDevice.default(for: .audio),
               let audioInput = try? AVCaptureDeviceInput(device: audioDev),
               self.session.canAddInput(audioInput) {
                self.session.addInputWithNoConnections(audioInput)
                let aOut = AVCaptureAudioDataOutput()
                aOut.setSampleBufferDelegate(self, queue: self.audioQueue)
                if self.session.canAddOutput(aOut) {
                    self.session.addOutputWithNoConnections(aOut)
                    self.audioOutput = aOut
                    if let aPort = audioInput.ports(for: .audio, sourceDeviceType: audioDev.deviceType, sourceDevicePosition: .unspecified).first {
                        let aConn = AVCaptureConnection(inputPorts: [aPort], output: aOut)
                        if self.session.canAddConnection(aConn) { self.session.addConnection(aConn) }
                    }
                }
            }

            self.session.commitConfiguration()
            self.session.startRunning()

            DispatchQueue.main.async {
                self.previewConnA = createdPrevA
                self.previewConnB = createdPrevB
                self.applyCurrentOrientationsOnMain()
                self.errorMessage = nil
                self.isRunning = self.session.isRunning
                self.statusMessage = "Dual 4:3 Open Gate • A:\(dimA.width)×\(dimA.height) | B:\(dimB.width)×\(dimB.height) → 1440×1080"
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

    private static func configureMultiCam4by3Format(
        for device: AVCaptureDevice,
        targetFPS: Double
    ) -> CMVideoDimensions {
        let multiCamFormats = device.formats.filter { $0.isMultiCamSupported }
        let formats4by3 = multiCamFormats.filter { fmt in
            let d = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
            guard d.height > 0 else { return false }
            let aspect = Double(d.width) / Double(d.height)
            return abs(aspect - (4.0 / 3.0)) < 0.03
        }
        let pool = formats4by3.isEmpty ? multiCamFormats : formats4by3
        let chosen = pool.sorted { lhs, rhs in
            let dl = CMVideoFormatDescriptionGetDimensions(lhs.formatDescription)
            let dr = CMVideoFormatDescriptionGetDimensions(rhs.formatDescription)
            let lScore = abs(Int(dl.width) - 1440)
            let rScore = abs(Int(dr.width) - 1440)
            return lScore < rScore
        }.first

        var resultDims = CMVideoDimensions(width: 1440, height: 1080)
        if let format = chosen {
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                device.activeFormat = format
                device.automaticallyAdjustsVideoHDREnabled = false
                if format.isVideoHDRSupported { device.isVideoHDREnabled = false }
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

    // MARK: - Simultaneous Dual-File 1440x1080 Open Gate Recording

    func toggleRecording() {
        if isRecording { stopRecording() } else { startRecording() }
    }

    private func startRecording() {
        guard isRunning, !isRecording else { return }

        // Lock both cameras to identical synced WB during recording so neither lens drifts mid-take!
        lockBothWBsForRecording()

        let base = clipStore.allocateNextClip(container: .mov).baseName
        clipBaseName = base
        let urlA = clipStore.clipsDirectoryURL.appendingPathComponent("\(base)_A.mov")
        let urlB = clipStore.clipsDirectoryURL.appendingPathComponent("\(base)_B.mov")
        try? FileManager.default.removeItem(at: urlA)
        try? FileManager.default.removeItem(at: urlB)

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: 1440,
            AVVideoHeightKey: 1080,
            AVVideoScalingModeKey: AVVideoScalingModeResizeAspectFill,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 22_000_000,
                AVVideoExpectedSourceFrameRateKey: targetFPS,
                AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main_AutoLevel as String
            ]
        ]

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000.0,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 256_000
        ]

        do {
            let wA = try AVAssetWriter(outputURL: urlA, fileType: .mov)
            wA.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)
            let vInA = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            vInA.expectsMediaDataInRealTime = true
            let aInA = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            aInA.expectsMediaDataInRealTime = true
            if wA.canAdd(vInA) { wA.add(vInA) }
            if wA.canAdd(aInA) { wA.add(aInA) }

            let wB = try AVAssetWriter(outputURL: urlB, fileType: .mov)
            wB.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)
            let vInB = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            vInB.expectsMediaDataInRealTime = true
            if wB.canAdd(vInB) { wB.add(vInB) }

            guard wA.startWriting(), wB.startWriting() else {
                errorMessage = "Gagal memulai dual AVAssetWriter."
                return
            }

            writerLock.lock()
            writerA = wA; videoInputA = vInA; audioInputA = aInA; startedA = false
            writerB = wB; videoInputB = vInB; startedB = false
            isWritingFlag = true
            writerLock.unlock()

            isRecording = true
            recordingDuration = 0
            recordingStartDate = Date()
            statusMessage = "REC Dual 1440×1080: \(base)_A & _B"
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
        let wB = writerB; let vB = videoInputB; let didB = startedB
        writerA = nil; videoInputA = nil; audioInputA = nil; startedA = false
        writerB = nil; videoInputB = nil; startedB = false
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
            group.enter()
            wB.finishWriting { group.leave() }
        } else {
            wB?.cancelWriting()
        }

        let base = clipBaseName
        group.notify(queue: .main) { [weak self] in
            self?.recordingDuration = 0
            self?.statusMessage = "Tersimpan: \(base)_A.mov & \(base)_B.mov (1440×1080 4:3)"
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

        if output === videoOutputA, let wA = writerA, let vA = videoInputA, wA.status == .writing {
            if !startedA {
                wA.startSession(atSourceTime: pts)
                startedA = true
            }
            if vA.isReadyForMoreMediaData {
                vA.append(sampleBuffer)
            }
        } else if output === videoOutputB, let wB = writerB, let vB = videoInputB, wB.status == .writing {
            if !startedB {
                wB.startSession(atSourceTime: pts)
                startedB = true
            }
            if vB.isReadyForMoreMediaData {
                vB.append(sampleBuffer)
            }
        } else if output === audioOutput, startedA, let wA = writerA, let aA = audioInputA, wA.status == .writing {
            if aA.isReadyForMoreMediaData {
                aA.append(sampleBuffer)
            }
        }
    }
}

// MARK: - Preview Layer SwiftUI Wrapper (Triggers Rotation Re-Sync on Layout!)

struct PreviewLayerHostView: UIViewRepresentable {
    let previewLayer: AVCaptureVideoPreviewLayer
    var onLayout: (() -> Void)? = nil

    func makeUIView(context: Context) -> LayerContainerView {
        let view = LayerContainerView()
        view.backgroundColor = .black
        view.hostedLayer = previewLayer
        view.onLayout = onLayout
        view.layer.addSublayer(previewLayer)
        return view
    }

    func updateUIView(_ uiView: LayerContainerView, context: Context) {
        uiView.onLayout = onLayout
        uiView.setNeedsLayout()
    }

    final class LayerContainerView: UIView {
        weak var hostedLayer: CALayer?
        var onLayout: (() -> Void)?
        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hostedLayer?.frame = bounds
            CATransaction.commit()
            onLayout?()
        }
    }
}

// MARK: - Multi-Cam Open Gate View

struct MultiCamOpenGateView: View {
    @StateObject private var engine: MultiCamOpenGateEngine
    let onClose: () -> Void

    init(clipStore: ClipStore, onClose: @escaping () -> Void) {
        _engine = StateObject(wrappedValue: MultiCamOpenGateEngine(clipStore: clipStore))
        self.onClose = onClose
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 8) {
                // Top Bar
                HStack(spacing: 8) {
                    Button {
                        engine.stop {
                            onClose()
                        }
                    } label: {
                        Label("Back", systemImage: "chevron.left")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.white.opacity(0.14))
                            .clipShape(Capsule())
                    }
                    .disabled(engine.isRecording)

                    Text("MULTI-CAM 4:3")
                        .font(.system(size: 10.5, weight: .heavy, design: .monospaced))
                        .foregroundColor(.cyan)

                    Spacer()

                    // Pair Switcher
                    HStack(spacing: 4) {
                        ForEach(MultiCamPairOption.allCases) { pair in
                            Button {
                                engine.switchPair(pair)
                            } label: {
                                Text(pair.shortLabel)
                                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                    .foregroundColor(engine.selectedPair == pair ? .black : .white)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 5)
                                    .background(engine.selectedPair == pair ? Color.cyan : Color.white.opacity(0.12))
                                    .clipShape(RoundedRectangle(cornerRadius: 5))
                            }
                            .disabled(engine.isRecording)
                        }
                    }

                    // Synced WB Selector (WB SYNC / 3200K / 4500K / 5600K / 6500K)
                    Button {
                        engine.cycleWBMode()
                    } label: {
                        Text(engine.wbMode == .syncAuto ? "WB SYNC \(engine.liveSyncedKelvin)K" : "WB \(engine.wbMode.shortLabel)")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundColor(.black)
                            .padding(.horizontal, 7)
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
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundColor(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 5)
                            .background(Color.blue)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                    }
                    .disabled(engine.isRecording)
                }
                .padding(.horizontal, 12)
                .padding(.top, 6)

                // Dual Side-by-Side 4:3 Landscape Viewfinders
                HStack(spacing: 8) {
                    ZStack(alignment: .topLeading) {
                        PreviewLayerHostView(previewLayer: engine.previewLayerA) {
                            engine.applyCurrentOrientationsOnMain()
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 8))

                        Text(engine.selectedPair.camAType.2)
                            .font(.system(size: 9.5, weight: .heavy, design: .monospaced))
                            .foregroundColor(.black)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Color.cyan)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                            .padding(8)
                    }

                    ZStack(alignment: .topLeading) {
                        PreviewLayerHostView(previewLayer: engine.previewLayerB) {
                            engine.applyCurrentOrientationsOnMain()
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 8))

                        Text(engine.selectedPair.camBType.2)
                            .font(.system(size: 9.5, weight: .heavy, design: .monospaced))
                            .foregroundColor(.black)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Color.orange)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                            .padding(8)
                    }
                }
                .padding(.horizontal, 12)

                // Bottom Bar: Status + Timecode + Record Button
                HStack {
                    Text(engine.errorMessage ?? engine.statusMessage)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundColor(engine.errorMessage != nil ? .red : .white.opacity(0.8))
                        .lineLimit(1)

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
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }
        }
        .onAppear { engine.start() }
        .onDisappear { engine.stop() }
    }

    private func formatDuration(_ sec: TimeInterval) -> String {
        let total = max(0, Int(sec))
        return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }
}
