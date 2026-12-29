import Accelerate
import AVFoundation
import CoreMedia
import Foundation
import QuartzCore
import UIKit

// MARK: - Audio Pro Options

enum MicModeOption: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto
    case stereoFull
    case backMic
    case frontMic
    case external

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "Auto (iPhone Camera)"
        case .stereoFull: return "Stereo Full (All Mics)"
        case .backMic: return "Mic Belakang (Back)"
        case .frontMic: return "Mic Depan (Front)"
        case .external: return "Mic Eksternal (Auto)"
        }
    }

    var shortLabel: String {
        switch self {
        case .auto: return "AUTO"
        case .stereoFull: return "STEREO"
        case .backMic: return "BACK"
        case .frontMic: return "FRONT"
        case .external: return "EXT"
        }
    }

    var subtitle: String {
        switch self {
        case .auto: return "Otomatis ikut arah lensa (Back/Front) & mic eksternal saat dicolok"
        case .stereoFull: return "Stereo 2-channel landscape pakai array mikrofon iPhone"
        case .backMic: return "Fokus tangkapan suara dari arah kamera belakang"
        case .frontMic: return "Fokus suara pembicara / kamera depan (vlog)"
        case .external: return "Prioritaskan mic Lightning / USB / 3.5mm / Bluetooth jika terhubung"
        }
    }
}

enum AudioCodecOption: String, CaseIterable, Identifiable, Codable, Sendable {
    case aac
    case pcm24Bit

    var id: String { rawValue }

    var label: String {
        switch self {
        case .aac: return "AAC 256 kbps"
        case .pcm24Bit: return "PCM 24-bit / 48 kHz Lossless (.mov)"
        }
    }

    var shortLabel: String {
        switch self {
        case .aac: return "AAC"
        case .pcm24Bit: return "PCM 24b"
        }
    }
}

enum AudioLowCutOption: String, CaseIterable, Identifiable, Codable, Sendable {
    case off
    case hz80
    case hz120

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: return "Off"
        case .hz80: return "80 Hz (Wind / Rumble)"
        case .hz120: return "120 Hz (Strong Low-Cut)"
        }
    }

    var shortLabel: String {
        switch self {
        case .off: return "OFF"
        case .hz80: return "80Hz"
        case .hz120: return "120Hz"
        }
    }

    var cutoffHz: Double? {
        switch self {
        case .off: return nil
        case .hz80: return 80.0
        case .hz120: return 120.0
        }
    }
}

// MARK: - Audio Input & Data Source Descriptors

struct AudioInputOption: Identifiable, Hashable, Sendable {
    let id: String // AVAudioSessionPortDescription.uid
    let name: String
    let portType: String
    let isExternal: Bool
}

struct AudioDataSourceOption: Identifiable, Hashable, Sendable {
    let id: Int // dataSourceID.intValue
    let name: String
    let polarPattern: String?
    let supportedPolarPatterns: [String]
}

struct AudioMeterLevels: Equatable, Sendable {
    let leftRMSdB: Float
    let rightRMSdB: Float
    let leftPeakdB: Float
    let rightPeakdB: Float
    let isClipping: Bool
    let channelCount: Int

    static let silence = AudioMeterLevels(
        leftRMSdB: -60,
        rightRMSdB: -60,
        leftPeakdB: -60,
        rightPeakdB: -60,
        isClipping: false,
        channelCount: 1
    )
}

struct AudioRouteSnapshot: Sendable {
    let inputs: [AudioInputOption]
    let activeDisplayName: String
    let compactDisplayName: String
    let activeMicMode: MicModeOption
    let externalInputName: String?
    let dataSources: [AudioDataSourceOption]
    let selectedDataSourceID: Int?
    let isAllMicsMode: Bool
    let supportedPolarPatterns: [String]
    let selectedPolarPattern: String?
    let isHeadphoneOutputConnected: Bool
    let activeOutputName: String
    let hotPlugWarning: String?
}

// MARK: - Lightweight 2nd-Order Butterworth High-Pass Biquad State (Per-Channel)

private struct HighPassBiquadState {
    var b0: Float = 1.0
    var b1: Float = 0.0
    var b2: Float = 0.0
    var a1: Float = 0.0
    var a2: Float = 0.0
    var z1L: Float = 0.0
    var z2L: Float = 0.0
    var z1R: Float = 0.0
    var z2R: Float = 0.0
    var configuredCutoff: Double = 0.0
    var configuredSampleRate: Double = 0.0

    mutating func configure(cutoffHz: Double, sampleRate: Double) {
        guard cutoffHz > 0, sampleRate > 0 else { return }
        if abs(cutoffHz - configuredCutoff) < 0.1 && abs(sampleRate - configuredSampleRate) < 1.0 {
            return
        }
        configuredCutoff = cutoffHz
        configuredSampleRate = sampleRate

        let w0 = 2.0 * Double.pi * cutoffHz / sampleRate
        let cosW0 = cos(w0)
        let sinW0 = sin(w0)
        let q = 0.7071067811865476 // Butterworth Q = 1/sqrt(2)
        let alpha = sinW0 / (2.0 * q)

        let a0 = 1.0 + alpha
        b0 = Float(((1.0 + cosW0) * 0.5) / a0)
        b1 = Float((-(1.0 + cosW0)) / a0)
        b2 = Float(((1.0 + cosW0) * 0.5) / a0)
        a1 = Float((-2.0 * cosW0) / a0)
        a2 = Float((1.0 - alpha) / a0)
        z1L = 0; z2L = 0; z1R = 0; z2R = 0
    }

    @inline(__always)
    mutating func processLeft(_ x: Float) -> Float {
        let y = b0 * x + z1L
        z1L = b1 * x - a1 * y + z2L
        z2L = b2 * x - a2 * y
        return y
    }

    @inline(__always)
    mutating func processRight(_ x: Float) -> Float {
        let y = b0 * x + z1R
        z1R = b1 * x - a1 * y + z2R
        z2R = b2 * x - a2 * y
        return y
    }
}

// MARK: - AudioManager (Apple Auto AGC + Stereo + DSP Low-Cut & Limiter + Wired/BT Headphone Monitor)

final class AudioManager {
    private let session = AVAudioSession.sharedInstance()
    private let stateLock = NSLock()

    private var lastMeterEmitTime: CFTimeInterval = 0
    private var autoLevelEnabled: Bool = true
    private var gainTrimDB: Float = 0.0
    private var lowCutOption: AudioLowCutOption = .off
    private var limiterEnabled: Bool = true
    private var headphoneMonitorEnabled: Bool = false
    private var mixBackgroundMusicEnabled: Bool = false
    private var currentMicMode: MicModeOption = .auto
    private var currentIsFrontLens: Bool = false
    private var currentStereoOrientation: AVAudioSession.StereoOrientation = .landscapeRight
    private var biquad = HighPassBiquadState()

    // Live Wired / Bluetooth A2DP Headphone Monitoring Engine
    private var monitorEngine: AVAudioEngine?
    private var monitorPlayerNode: AVAudioPlayerNode?
    private var monitorFormat: AVAudioFormat?
    private var isHeadphoneOutputConnected: Bool = false
    private var activeMonitorBuffers: Int = 0

    var onMeterUpdate: ((AudioMeterLevels) -> Void)?
    var onRouteChanged: ((AudioRouteSnapshot) -> Void)?
    /// Invoked whenever input channel count / polar pattern changes so `CameraEngine` refreshes its audio connection.
    var onAudioFormatNeedsRefresh: (() -> Void)?

    init() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification,
            object: session
        )
    }

    deinit {
        stopMonitorEngineLocked()
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Session Configuration

    private func currentCategoryOptions() -> AVAudioSession.CategoryOptions {
        var opts: AVAudioSession.CategoryOptions = [.allowBluetooth, .defaultToSpeaker]
        if headphoneMonitorEnabled {
            opts.insert(.allowBluetoothA2DP)
        }
        if mixBackgroundMusicEnabled {
            opts.insert(.mixWithOthers)
        }
        return opts
    }

    func configureSession(sampleRate: Double = 48_000.0) {
        do {
            try session.setCategory(
                .playAndRecord,
                mode: .videoRecording,
                options: currentCategoryOptions()
            )
            try session.setPreferredSampleRate(sampleRate)
            try session.setActive(true)
        } catch {
            // Non-fatal if mic permission denied
        }
        updateHeadphoneStateAndMonitor()
        emitCurrentRoutes(hotPlugWarning: nil)
    }

    func updateInterfaceOrientation(_ orientation: UIInterfaceOrientation) {
        let stereo: AVAudioSession.StereoOrientation
        switch orientation {
        case .landscapeLeft: stereo = .landscapeLeft
        case .landscapeRight: stereo = .landscapeRight
        default: stereo = .landscapeRight
        }
        currentStereoOrientation = stereo
        try? session.setPreferredInputOrientation(stereo)
    }

    func setAutoLevelEnabled(_ enabled: Bool) {
        stateLock.lock()
        autoLevelEnabled = enabled
        let trim = gainTrimDB
        stateLock.unlock()

        if !enabled {
            applyHardwareGain(trimDB: trim)
        }
    }

    func setGainTrimDB(_ db: Float) {
        let clamped = min(max(db, -18.0), 18.0)
        stateLock.lock()
        gainTrimDB = clamped
        let isAuto = autoLevelEnabled
        stateLock.unlock()

        if !isAuto {
            applyHardwareGain(trimDB: clamped)
        }
    }

    private func applyHardwareGain(trimDB: Float) {
        if session.isInputGainSettable {
            let normalized = min(max(0.75 + (trimDB / 36.0), 0.05), 1.0)
            try? session.setInputGain(normalized)
        }
    }

    func setLowCutOption(_ option: AudioLowCutOption) {
        stateLock.lock()
        lowCutOption = option
        stateLock.unlock()
    }

    func setLimiterEnabled(_ enabled: Bool) {
        stateLock.lock()
        limiterEnabled = enabled
        stateLock.unlock()
    }

    func setHeadphoneMonitorEnabled(_ enabled: Bool) {
        stateLock.lock()
        headphoneMonitorEnabled = enabled
        stateLock.unlock()
        reapplyCategoryOptions()
        updateHeadphoneStateAndMonitor()
        emitCurrentRoutes(hotPlugWarning: nil)
    }

    func setMixBackgroundMusicEnabled(_ enabled: Bool) {
        stateLock.lock()
        mixBackgroundMusicEnabled = enabled
        stateLock.unlock()
        reapplyCategoryOptions()
    }

    private func reapplyCategoryOptions() {
        do {
            try session.setCategory(
                .playAndRecord,
                mode: .videoRecording,
                options: currentCategoryOptions()
            )
            try session.setActive(true)
        } catch {}
    }

    /// Applies the unified clean Mic Mode (Auto iPhone Camera / Stereo Full / Back / Front / External).
    func applyMicMode(_ mode: MicModeOption, isFrontLens: Bool) {
        stateLock.lock()
        currentMicMode = mode
        currentIsFrontLens = isFrontLens
        stateLock.unlock()

        configureSessionForActiveMicMode(notifyRefresh: true, hotPlugWarning: nil)
    }

    /// Updates active lens direction so `.auto` mode automatically switches Back ↔ Front mic like native iPhone Camera.
    func updateActiveLens(isFrontLens: Bool) {
        stateLock.lock()
        let prev = currentIsFrontLens
        let mode = currentMicMode
        currentIsFrontLens = isFrontLens
        stateLock.unlock()

        if mode == .auto && prev != isFrontLens {
            configureSessionForActiveMicMode(notifyRefresh: true, hotPlugWarning: nil)
        }
    }

    private func configureSessionForActiveMicMode(notifyRefresh: Bool, hotPlugWarning: String?) {
        stateLock.lock()
        let mode = currentMicMode
        let isFront = currentIsFrontLens
        let stereoOrient = currentStereoOrientation
        stateLock.unlock()

        let available = session.availableInputs ?? []
        let builtIn = available.first(where: { $0.portType == .builtInMic })
        let external = available.first(where: { $0.portType != .builtInMic })

        do {
            try session.setCategory(
                .playAndRecord,
                mode: .videoRecording,
                options: currentCategoryOptions()
            )
            try session.setPreferredSampleRate(48_000)

            switch mode {
            case .auto:
                if let ext = external {
                    try session.setPreferredInput(ext)
                    if session.maximumInputNumberOfChannels >= 2 {
                        try? session.setPreferredInputNumberOfChannels(2)
                    }
                } else if let bi = builtIn {
                    try session.setPreferredInput(bi)
                    selectBuiltInDataSource(
                        builtIn: bi,
                        preferredOrientation: isFront ? .front : .back,
                        preferStereo: true,
                        stereoOrientation: stereoOrient
                    )
                }

            case .stereoFull:
                if let bi = builtIn {
                    try session.setPreferredInput(bi)
                    selectBuiltInDataSource(
                        builtIn: bi,
                        preferredOrientation: .back,
                        preferStereo: true,
                        stereoOrientation: stereoOrient
                    )
                }

            case .backMic:
                if let bi = builtIn {
                    try session.setPreferredInput(bi)
                    selectBuiltInDataSource(
                        builtIn: bi,
                        preferredOrientation: .back,
                        preferStereo: true,
                        stereoOrientation: stereoOrient
                    )
                }

            case .frontMic:
                if let bi = builtIn {
                    try session.setPreferredInput(bi)
                    selectBuiltInDataSource(
                        builtIn: bi,
                        preferredOrientation: .front,
                        preferStereo: true,
                        stereoOrientation: stereoOrient
                    )
                }

            case .external:
                if let ext = external {
                    try session.setPreferredInput(ext)
                    if session.maximumInputNumberOfChannels >= 2 {
                        try? session.setPreferredInputNumberOfChannels(2)
                    }
                } else if let bi = builtIn {
                    try session.setPreferredInput(bi)
                    selectBuiltInDataSource(
                        builtIn: bi,
                        preferredOrientation: isFront ? .front : .back,
                        preferStereo: true,
                        stereoOrientation: stereoOrient
                    )
                }
            }

            try session.setActive(true)
        } catch {
            // Best-effort fallback
        }

        updateHeadphoneStateAndMonitor()
        if notifyRefresh {
            onAudioFormatNeedsRefresh?()
        }
        emitCurrentRoutes(hotPlugWarning: hotPlugWarning)
    }

    private func selectBuiltInDataSource(
        builtIn: AVAudioSessionPortDescription,
        preferredOrientation: AVAudioSession.Orientation,
        preferStereo: Bool,
        stereoOrientation: AVAudioSession.StereoOrientation
    ) {
        guard let sources = builtIn.dataSources, !sources.isEmpty else {
            try? builtIn.setPreferredDataSource(nil)
            return
        }

        let chosen = sources.first(where: { $0.orientation == preferredOrientation })
            ?? sources.first(where: { $0.supportedPolarPatterns?.contains(.stereo) == true })
            ?? sources.first

        guard let ds = chosen else { return }

        if preferStereo, ds.supportedPolarPatterns?.contains(.stereo) == true {
            try? ds.setPreferredPolarPattern(.stereo)
            try? builtIn.setPreferredDataSource(ds)
            try? session.setPreferredInputOrientation(stereoOrientation)
            if session.maximumInputNumberOfChannels >= 2 {
                try? session.setPreferredInputNumberOfChannels(2)
            }
        } else {
            if ds.supportedPolarPatterns?.contains(.cardioid) == true {
                try? ds.setPreferredPolarPattern(.cardioid)
            } else if ds.supportedPolarPatterns?.contains(.omnidirectional) == true {
                try? ds.setPreferredPolarPattern(.omnidirectional)
            }
            try? builtIn.setPreferredDataSource(ds)
            try? session.setPreferredInputNumberOfChannels(1)
        }
    }

    /// Legacy compatibility wrappers routing into the simplified Mic Mode system.
    func selectAllMicsAutoStereo() {
        applyMicMode(.stereoFull, isFrontLens: currentIsFrontLens)
    }

    func selectInput(uid: String) {
        guard let port = session.availableInputs?.first(where: { $0.uid == uid }) else { return }
        if port.portType != .builtInMic {
            applyMicMode(.external, isFrontLens: currentIsFrontLens)
        } else {
            applyMicMode(.auto, isFrontLens: currentIsFrontLens)
        }
    }

    func selectDataSource(id: Int) {
        guard let activeInput = session.currentRoute.inputs.first,
              let ds = activeInput.dataSources?.first(where: { $0.dataSourceID.intValue == id }) else {
            return
        }
        if ds.orientation == .front {
            applyMicMode(.frontMic, isFrontLens: currentIsFrontLens)
        } else {
            applyMicMode(.backMic, isFrontLens: currentIsFrontLens)
        }
    }

    func selectPolarPattern(rawValue: String) {
        // Polar pattern menu removed in favor of simplified MicModeOption
        emitCurrentRoutes(hotPlugWarning: nil)
    }

    func refreshRoutes() {
        updateHeadphoneStateAndMonitor()
        emitCurrentRoutes(hotPlugWarning: nil)
    }

    // MARK: - Live Headphone Monitor Engine (Wired / Lightning / Bluetooth A2DP Only — Zero Speaker Feedback)

    private func detectExternalHeadphoneOutput() -> (connected: Bool, name: String) {
        let externalTypes: Set<AVAudioSession.Port> = [
            .headphones,
            .bluetoothA2DP,
            .bluetoothHFP,
            .bluetoothLE,
            .usbAudio,
            .lineOut
        ]
        if let out = session.currentRoute.outputs.first(where: { externalTypes.contains($0.portType) }) {
            return (true, out.portName)
        }
        return (false, session.currentRoute.outputs.first?.portName ?? "Speaker")
    }

    private func updateHeadphoneStateAndMonitor() {
        let info = detectExternalHeadphoneOutput()
        stateLock.lock()
        isHeadphoneOutputConnected = info.connected
        let shouldRun = headphoneMonitorEnabled && info.connected
        if !shouldRun {
            stopMonitorEngineLocked()
        }
        stateLock.unlock()
    }

    private func ensureMonitorEngineLocked(sampleRate: Double, channels: Int) -> (AVAudioPlayerNode, AVAudioFormat)? {
        let ch = AVAudioChannelCount(max(1, min(2, channels)))
        if let eng = monitorEngine,
           let node = monitorPlayerNode,
           let fmt = monitorFormat,
           abs(fmt.sampleRate - sampleRate) < 1.0,
           fmt.channelCount == ch,
           eng.isRunning {
            return (node, fmt)
        }

        stopMonitorEngineLocked()

        guard let fmt = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: ch,
            interleaved: false
        ) else {
            return nil
        }

        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: fmt)
        engine.mainMixerNode.outputVolume = 1.0

        do {
            try engine.start()
            node.play()
            monitorEngine = engine
            monitorPlayerNode = node
            monitorFormat = fmt
            activeMonitorBuffers = 0
            return (node, fmt)
        } catch {
            return nil
        }
    }

    private func stopMonitorEngineLocked() {
        monitorPlayerNode?.stop()
        monitorEngine?.stop()
        monitorPlayerNode = nil
        monitorEngine = nil
        monitorFormat = nil
        activeMonitorBuffers = 0
    }

    // MARK: - Hot-Plug Protection

    @objc private func handleRouteChange(_ notification: Notification) {
        let reasonValue = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
        let reason = reasonValue.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))

        stateLock.lock()
        let mode = currentMicMode
        stateLock.unlock()

        if reason == .oldDeviceUnavailable {
            configureSessionForActiveMicMode(
                notifyRefresh: true,
                hotPlugWarning: "Perangkat audio tercabut — otomatis beralih aman."
            )
            return
        }

        if reason == .newDeviceAvailable && (mode == .auto || mode == .external) {
            configureSessionForActiveMicMode(notifyRefresh: true, hotPlugWarning: nil)
            return
        }

        updateHeadphoneStateAndMonitor()
        emitCurrentRoutes(hotPlugWarning: nil)
    }

    private func emitCurrentRoutes(hotPlugWarning: String?) {
        let inputs = (session.availableInputs ?? []).map { port in
            AudioInputOption(
                id: port.uid,
                name: port.portName,
                portType: port.portType.rawValue,
                isExternal: port.portType != .builtInMic
            )
        }

        stateLock.lock()
        let mode = currentMicMode
        let isFront = currentIsFrontLens
        stateLock.unlock()

        let currentInput = session.currentRoute.inputs.first
        let activeDS = currentInput?.selectedDataSource
        let activePolar = activeDS?.selectedPolarPattern?.rawValue
        let isBuiltIn = (currentInput?.portType == .builtInMic)
        let outInfo = detectExternalHeadphoneOutput()
        let externalInputName = inputs.first(where: \.isExternal)?.name

        let displayLabel: String
        let compactLabel: String
        if !isBuiltIn, let rawName = currentInput?.portName {
            displayLabel = rawName
            compactLabel = rawName
        } else {
            switch mode {
            case .auto:
                let dir = activeDS?.dataSourceName ?? (isFront ? "Front" : "Back")
                displayLabel = "Auto (\(dir) Stereo)"
                compactLabel = "Auto (\(dir))"
            case .stereoFull:
                displayLabel = "Stereo Full (All Mics)"
                compactLabel = "Stereo Full"
            case .backMic:
                displayLabel = "iPhone Mic (Back)"
                compactLabel = "Back Mic"
            case .frontMic:
                displayLabel = "iPhone Mic (Front)"
                compactLabel = "Front Mic"
            case .external:
                let dir = activeDS?.dataSourceName ?? "Auto"
                displayLabel = "iPhone Mic (\(dir) • No Ext)"
                compactLabel = "Auto (\(dir))"
            }
        }

        let dataSources = (currentInput?.dataSources ?? []).map { ds in
            AudioDataSourceOption(
                id: ds.dataSourceID.intValue,
                name: ds.dataSourceName,
                polarPattern: ds.selectedPolarPattern?.rawValue,
                supportedPolarPatterns: (ds.supportedPolarPatterns ?? []).map(\.rawValue)
            )
        }

        let supportedPolars = (activeDS?.supportedPolarPatterns ?? []).map(\.rawValue)

        let snapshot = AudioRouteSnapshot(
            inputs: inputs,
            activeDisplayName: displayLabel,
            compactDisplayName: compactLabel,
            activeMicMode: mode,
            externalInputName: externalInputName,
            dataSources: dataSources,
            selectedDataSourceID: activeDS?.dataSourceID.intValue,
            isAllMicsMode: isBuiltIn && mode == .stereoFull,
            supportedPolarPatterns: supportedPolars,
            selectedPolarPattern: activePolar,
            isHeadphoneOutputConnected: outInfo.connected,
            activeOutputName: outInfo.name,
            hotPlugWarning: hotPlugWarning
        )

        DispatchQueue.main.async { [weak self] in
            self?.onRouteChanged?(snapshot)
        }
    }

    // MARK: - Real-Time DSP (Low-Cut + Soft-Knee Limiter) + Live Headphone Monitor + vDSP VU Metering

    /// Processes optional Low-Cut Wind Filter & -1.5 dBFS Soft-Knee Limiter, feeds Headphone Monitor,
    /// updates Stereo VU meter, and returns the (optionally DSP-processed) `CMSampleBuffer` for recording.
    func processAndFilterAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) -> CMSampleBuffer {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return sampleBuffer
        }
        let asbd = asbdPtr.pointee
        let channels = max(1, Int(asbd.mChannelsPerFrame))
        let sampleRate = asbd.mSampleRate > 0 ? asbd.mSampleRate : 48_000.0
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let bitsPerChannel = Int(asbd.mBitsPerChannel)

        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return sampleBuffer }
        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        )
        guard status == kCMBlockBufferNoErr, let rawPtr = dataPointer, totalLength > 0 else {
            return sampleBuffer
        }

        let now = CACurrentMediaTime()
        stateLock.lock()
        let isAuto = autoLevelEnabled
        let trimDB = isAuto ? 0.0 : gainTrimDB
        let lowCut = lowCutOption
        let limiter = limiterEnabled
        let shouldMonitor = headphoneMonitorEnabled && isHeadphoneOutputConnected
        let shouldEmitMeter = (now - lastMeterEmitTime >= 0.05)
        if shouldEmitMeter { lastMeterEmitTime = now }
        stateLock.unlock()

        let needsDSP = (lowCut != .off) || limiter
        let needsFloatExtraction = needsDSP || shouldMonitor || shouldEmitMeter
        guard needsFloatExtraction else { return sampleBuffer }

        var leftSamples: [Float] = []
        var rightSamples: [Float] = []
        var frameCount: Int = 0

        if isFloat && bitsPerChannel == 32 {
            let floatCount = totalLength / MemoryLayout<Float>.stride
            let floatPtr = UnsafeRawPointer(rawPtr).bindMemory(to: Float.self, capacity: floatCount)
            if channels == 1 {
                frameCount = floatCount
                leftSamples = Array(UnsafeBufferPointer(start: floatPtr, count: frameCount))
                rightSamples = leftSamples
            } else if isNonInterleaved {
                frameCount = floatCount / channels
                leftSamples = Array(UnsafeBufferPointer(start: floatPtr, count: frameCount))
                rightSamples = Array(UnsafeBufferPointer(start: floatPtr.advanced(by: frameCount), count: frameCount))
            } else {
                frameCount = floatCount / channels
                leftSamples = [Float](repeating: 0, count: frameCount)
                rightSamples = [Float](repeating: 0, count: frameCount)
                for i in 0..<frameCount {
                    leftSamples[i] = floatPtr[i * channels]
                    rightSamples[i] = floatPtr[i * channels + 1]
                }
            }
        } else if !isFloat && bitsPerChannel == 16 {
            let int16Count = totalLength / MemoryLayout<Int16>.stride
            guard int16Count > 0 else { return sampleBuffer }
            let int16Ptr = UnsafeRawPointer(rawPtr).bindMemory(to: Int16.self, capacity: int16Count)
            var floats = [Float](repeating: 0, count: int16Count)
            vDSP_vflt16(int16Ptr, 1, &floats, 1, vDSP_Length(int16Count))
            var scale: Float = 1.0 / 32768.0
            vDSP_vsmul(floats, 1, &scale, &floats, 1, vDSP_Length(int16Count))

            if channels == 1 {
                frameCount = int16Count
                leftSamples = floats
                rightSamples = floats
            } else if isNonInterleaved {
                frameCount = int16Count / channels
                leftSamples = Array(floats[0..<frameCount])
                rightSamples = Array(floats[frameCount..<(frameCount * 2)])
            } else {
                frameCount = int16Count / channels
                leftSamples = [Float](repeating: 0, count: frameCount)
                rightSamples = [Float](repeating: 0, count: frameCount)
                for i in 0..<frameCount {
                    leftSamples[i] = floats[i * channels]
                    rightSamples[i] = floats[i * channels + 1]
                }
            }
        } else {
            return sampleBuffer
        }

        guard frameCount > 0 else { return sampleBuffer }

        // 1. Optional Real-Time DSP: Butterworth Low-Cut Biquad + Soft-Knee -1.5 dBFS Limiter
        var outputSampleBuffer = sampleBuffer
        if needsDSP {
            if let cutoff = lowCut.cutoffHz {
                stateLock.lock()
                biquad.configure(cutoffHz: cutoff, sampleRate: sampleRate)
                for i in 0..<frameCount {
                    leftSamples[i] = biquad.processLeft(leftSamples[i])
                }
                if channels >= 2 {
                    for i in 0..<frameCount {
                        rightSamples[i] = biquad.processRight(rightSamples[i])
                    }
                } else {
                    rightSamples = leftSamples
                }
                stateLock.unlock()
            }

            if limiter {
                // Soft-knee limiter: transparent below -3 dBFS (0.708), smoothly saturates toward -1.5 dBFS (0.841)
                let knee: Float = 0.708
                let ceiling: Float = 0.841
                let headroom: Float = ceiling - knee
                @inline(__always)
                func softLimit(_ x: Float) -> Float {
                    let a = abs(x)
                    if a <= knee { return x }
                    let over = (a - knee) / max(headroom, 1e-4)
                    let shaped = knee + headroom * tanhf(over)
                    return x >= 0 ? shaped : -shaped
                }
                for i in 0..<frameCount {
                    leftSamples[i] = softLimit(leftSamples[i])
                }
                if channels >= 2 {
                    for i in 0..<frameCount {
                        rightSamples[i] = softLimit(rightSamples[i])
                    }
                } else {
                    rightSamples = leftSamples
                }
            }

            if let rebuilt = Self.buildProcessedSampleBuffer(
                original: sampleBuffer,
                formatDesc: formatDesc,
                left: leftSamples,
                right: rightSamples,
                channels: channels,
                isFloat: isFloat,
                isNonInterleaved: isNonInterleaved
            ) {
                outputSampleBuffer = rebuilt
            }
        }

        // 2. Optional Live Wired / Bluetooth A2DP Headphone Monitoring
        if shouldMonitor {
            scheduleMonitorPlayback(
                left: leftSamples,
                right: rightSamples,
                channels: channels,
                sampleRate: sampleRate
            )
        }

        // 3. Stereo VU Metering via Accelerate/vDSP (~20 Hz)
        if shouldEmitMeter {
            var lRMS: Float = 0, rRMS: Float = 0
            var lPeak: Float = 0, rPeak: Float = 0

            vDSP_rmsqv(leftSamples, 1, &lRMS, vDSP_Length(frameCount))
            vDSP_rmsqv(rightSamples, 1, &rRMS, vDSP_Length(frameCount))
            vDSP_maxmgv(leftSamples, 1, &lPeak, vDSP_Length(frameCount))
            vDSP_maxmgv(rightSamples, 1, &rPeak, vDSP_Length(frameCount))

            func toDBFS(_ value: Float) -> Float {
                let db = 20.0 * log10f(max(value, 1e-6)) + trimDB
                return min(max(db, -60.0), 3.0)
            }

            let lPeakDB = toDBFS(lPeak)
            let rPeakDB = toDBFS(rPeak)
            let levels = AudioMeterLevels(
                leftRMSdB: toDBFS(lRMS),
                rightRMSdB: toDBFS(rRMS),
                leftPeakdB: lPeakDB,
                rightPeakdB: rPeakDB,
                isClipping: lPeakDB >= -0.5 || rPeakDB >= -0.5,
                channelCount: channels
            )

            DispatchQueue.main.async { [weak self] in
                self?.onMeterUpdate?(levels)
            }
        }

        return outputSampleBuffer
    }

    private func scheduleMonitorPlayback(
        left: [Float],
        right: [Float],
        channels: Int,
        sampleRate: Double
    ) {
        stateLock.lock()
        guard headphoneMonitorEnabled && isHeadphoneOutputConnected else {
            stateLock.unlock()
            return
        }
        // Drop excess buffers if queue backs up (>4 buffers) to keep monitoring ultra-low-latency!
        guard activeMonitorBuffers < 4,
              let (node, fmt) = ensureMonitorEngineLocked(sampleRate: sampleRate, channels: channels) else {
            stateLock.unlock()
            return
        }
        activeMonitorBuffers += 1
        stateLock.unlock()

        let frameCount = AVAudioFrameCount(left.count)
        guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frameCount) else {
            stateLock.lock()
            activeMonitorBuffers = max(0, activeMonitorBuffers - 1)
            stateLock.unlock()
            return
        }
        pcmBuffer.frameLength = frameCount
        if let chData = pcmBuffer.floatChannelData {
            left.withUnsafeBufferPointer { src in
                if let base = src.baseAddress {
                    chData[0].update(from: base, count: left.count)
                }
            }
            if fmt.channelCount >= 2 {
                right.withUnsafeBufferPointer { src in
                    if let base = src.baseAddress {
                        chData[1].update(from: base, count: right.count)
                    }
                }
            }
        }

        node.scheduleBuffer(pcmBuffer) { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            self.activeMonitorBuffers = max(0, self.activeMonitorBuffers - 1)
            self.stateLock.unlock()
        }
    }

    private static func buildProcessedSampleBuffer(
        original: CMSampleBuffer,
        formatDesc: CMAudioFormatDescription,
        left: [Float],
        right: [Float],
        channels: Int,
        isFloat: Bool,
        isNonInterleaved: Bool
    ) -> CMSampleBuffer? {
        let frameCount = left.count
        let pts = CMSampleBufferGetPresentationTimeStamp(original)
        let numSamples = CMSampleBufferGetNumSamples(original)

        var outBlock: CMBlockBuffer?
        let byteCount: Int

        if isFloat {
            var packed: [Float]
            if channels == 1 {
                packed = left
            } else if isNonInterleaved {
                packed = left + right
            } else {
                packed = [Float](repeating: 0, count: frameCount * channels)
                for i in 0..<frameCount {
                    packed[i * channels] = left[i]
                    packed[i * channels + 1] = right[i]
                }
            }
            byteCount = packed.count * MemoryLayout<Float>.stride
            guard CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: byteCount,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: byteCount,
                flags: 0,
                blockBufferOut: &outBlock
            ) == kCMBlockBufferNoErr, let block = outBlock else { return nil }

            let copyStatus = packed.withUnsafeBytes { raw -> OSStatus in
                guard let base = raw.baseAddress else { return -1 }
                return CMBlockBufferReplaceDataBytes(
                    with: base,
                    blockBuffer: block,
                    offsetIntoDestination: 0,
                    dataLength: byteCount
                )
            }
            guard copyStatus == kCMBlockBufferNoErr else { return nil }
        } else {
            var packed = [Int16](repeating: 0, count: frameCount * channels)
            @inline(__always)
            func toInt16(_ f: Float) -> Int16 {
                let clamped = min(max(f, -1.0), 0.99996948)
                return Int16((clamped * 32767.0).rounded())
            }
            if channels == 1 {
                for i in 0..<frameCount { packed[i] = toInt16(left[i]) }
            } else if isNonInterleaved {
                for i in 0..<frameCount {
                    packed[i] = toInt16(left[i])
                    packed[frameCount + i] = toInt16(right[i])
                }
            } else {
                for i in 0..<frameCount {
                    packed[i * channels] = toInt16(left[i])
                    packed[i * channels + 1] = toInt16(right[i])
                }
            }
            byteCount = packed.count * MemoryLayout<Int16>.stride
            guard CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: byteCount,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: byteCount,
                flags: 0,
                blockBufferOut: &outBlock
            ) == kCMBlockBufferNoErr, let block = outBlock else { return nil }

            let copyStatus = packed.withUnsafeBytes { raw -> OSStatus in
                guard let base = raw.baseAddress else { return -1 }
                return CMBlockBufferReplaceDataBytes(
                    with: base,
                    blockBuffer: block,
                    offsetIntoDestination: 0,
                    dataLength: byteCount
                )
            }
            guard copyStatus == kCMBlockBufferNoErr else { return nil }
        }

        guard let block = outBlock else { return nil }
        var newSampleBuffer: CMSampleBuffer?
        let createStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: formatDesc,
            sampleCount: numSamples,
            presentationTimeStamp: pts,
            packetDescriptions: nil,
            sampleBufferOut: &newSampleBuffer
        )
        guard createStatus == noErr else { return nil }
        return newSampleBuffer
    }
}
