import Accelerate
import AVFoundation
import CoreMedia
import Foundation
import QuartzCore
import UIKit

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
    let dataSources: [AudioDataSourceOption]
    let selectedDataSourceID: Int?
    let isAllMicsMode: Bool
    let supportedPolarPatterns: [String]
    let selectedPolarPattern: String?
    let hotPlugWarning: String?
}

// MARK: - AudioManager (All Mics Auto Stereo/Omni + Route/Polar Picker + Hot-Plug + vDSP VU)

final class AudioManager {
    private let session = AVAudioSession.sharedInstance()
    private let meterLock = NSLock()
    private var lastMeterEmitTime: CFTimeInterval = 0
    private var gainTrimDB: Float = 0.0
    private var isAllMicsPreferred: Bool = false
    private var currentStereoOrientation: AVAudioSession.StereoOrientation = .landscapeRight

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
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Session Configuration

    func configureSession(sampleRate: Double = 48_000.0) {
        do {
            try session.setCategory(
                .playAndRecord,
                mode: .videoRecording,
                options: [.allowBluetooth, .defaultToSpeaker]
            )
            try session.setPreferredSampleRate(sampleRate)
            try session.setActive(true)
        } catch {
            // Non-fatal if mic permission denied
        }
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

    func setGainTrimDB(_ db: Float) {
        meterLock.lock()
        gainTrimDB = min(max(db, -18.0), 18.0)
        meterLock.unlock()

        if session.isInputGainSettable {
            let normalized = min(max(0.75 + (db / 36.0), 0.05), 1.0)
            try? session.setInputGain(normalized)
        }
    }

    /// Engages iPhone 11 Pro true 2-channel Stereo capture across built-in mic array.
    func selectAllMicsAutoStereo() {
        isAllMicsPreferred = true
        guard let builtIn = session.availableInputs?.first(where: { $0.portType == .builtInMic }) else {
            emitCurrentRoutes(hotPlugWarning: nil)
            return
        }

        do {
            try session.setCategory(
                .playAndRecord,
                mode: .videoRecording,
                options: [.allowBluetooth, .defaultToSpeaker]
            )
            try session.setPreferredSampleRate(48_000)
            try session.setPreferredInput(builtIn)

            // Prefer Back or Front dataSource that supports `.stereo` (Bottom mic on iPhone 11 Pro is mono!)
            if let sources = builtIn.dataSources {
                let stereoSources = sources.filter { $0.supportedPolarPatterns?.contains(.stereo) == true }
                let chosen = stereoSources.first(where: { $0.orientation == .back })
                    ?? stereoSources.first(where: { $0.orientation == .front })
                    ?? stereoSources.first

                if let ds = chosen {
                    try ds.setPreferredPolarPattern(.stereo)
                    try builtIn.setPreferredDataSource(ds)
                    try session.setPreferredInputOrientation(currentStereoOrientation)
                } else {
                    try builtIn.setPreferredDataSource(nil)
                }
            }

            // CRITICAL: Explicitly request 2 input channels so AVAudioSession switches bus from Mono (1) -> Stereo (2)!
            if session.maximumInputNumberOfChannels >= 2 {
                try session.setPreferredInputNumberOfChannels(2)
            }
            try session.setActive(true)
        } catch {
            // Best-effort fallback
        }

        onAudioFormatNeedsRefresh?()
        emitCurrentRoutes(hotPlugWarning: nil)
    }

    func selectInput(uid: String) {
        isAllMicsPreferred = false
        guard let port = session.availableInputs?.first(where: { $0.uid == uid }) else { return }
        try? session.setPreferredInput(port)
        if session.maximumInputNumberOfChannels >= 2 {
            try? session.setPreferredInputNumberOfChannels(2)
        }
        onAudioFormatNeedsRefresh?()
        emitCurrentRoutes(hotPlugWarning: nil)
    }

    func selectDataSource(id: Int) {
        isAllMicsPreferred = false
        guard let activeInput = session.currentRoute.inputs.first,
              let ds = activeInput.dataSources?.first(where: { $0.dataSourceID.intValue == id }) else {
            return
        }
        try? activeInput.setPreferredDataSource(ds)
        if ds.selectedPolarPattern == .stereo {
            try? session.setPreferredInputOrientation(currentStereoOrientation)
            if session.maximumInputNumberOfChannels >= 2 {
                try? session.setPreferredInputNumberOfChannels(2)
            }
        }
        onAudioFormatNeedsRefresh?()
        emitCurrentRoutes(hotPlugWarning: nil)
    }

    func selectPolarPattern(rawValue: String) {
        guard let activeInput = session.currentRoute.inputs.first,
              let ds = activeInput.selectedDataSource ?? activeInput.dataSources?.first else {
            return
        }
        let pattern = AVAudioSession.PolarPattern(rawValue: rawValue)
        guard ds.supportedPolarPatterns?.contains(pattern) == true else { return }

        try? ds.setPreferredPolarPattern(pattern)
        try? activeInput.setPreferredDataSource(ds)
        if pattern == .stereo {
            try? session.setPreferredInputOrientation(currentStereoOrientation)
            if session.maximumInputNumberOfChannels >= 2 {
                try? session.setPreferredInputNumberOfChannels(2)
            }
        } else {
            try? session.setPreferredInputNumberOfChannels(1)
        }
        onAudioFormatNeedsRefresh?()
        emitCurrentRoutes(hotPlugWarning: nil)
    }

    func refreshRoutes() {
        emitCurrentRoutes(hotPlugWarning: nil)
    }

    // MARK: - Hot-Plug Protection

    @objc private func handleRouteChange(_ notification: Notification) {
        let reasonValue = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
        let reason = reasonValue.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))

        var warning: String?
        if reason == .oldDeviceUnavailable {
            if let builtIn = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
                try? session.setPreferredInput(builtIn)
            }
            warning = "Mic eksternal tercabut — otomatis beralih ke mic internal."
        }

        emitCurrentRoutes(hotPlugWarning: warning)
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

        let currentInput = session.currentRoute.inputs.first
        let activeDS = currentInput?.selectedDataSource
        let activePolar = activeDS?.selectedPolarPattern?.rawValue
        let isBuiltIn = (currentInput?.portType == .builtInMic)

        let displayLabel: String
        if isBuiltIn && isAllMicsPreferred {
            displayLabel = (activePolar == AVAudioSession.PolarPattern.stereo.rawValue)
                ? "All Mics (Stereo)"
                : "All Mics (Omni)"
        } else if isBuiltIn, let dsName = activeDS?.dataSourceName {
            if let polar = activePolar, polar == AVAudioSession.PolarPattern.stereo.rawValue {
                displayLabel = "iPhone Mic (\(dsName) • Stereo)"
            } else {
                displayLabel = "iPhone Mic (\(dsName))"
            }
        } else {
            displayLabel = currentInput?.portName ?? "iPhone Microphone"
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
            dataSources: dataSources,
            selectedDataSourceID: activeDS?.dataSourceID.intValue,
            isAllMicsMode: isBuiltIn && isAllMicsPreferred,
            supportedPolarPatterns: supportedPolars,
            selectedPolarPattern: activePolar,
            hotPlugWarning: hotPlugWarning
        )

        DispatchQueue.main.async { [weak self] in
            self?.onRouteChanged?(snapshot)
        }
    }

    // MARK: - Real-Time Stereo VU Metering via Accelerate/vDSP

    func processAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        let now = CACurrentMediaTime()
        meterLock.lock()
        let trimDB = gainTrimDB
        if now - lastMeterEmitTime < 0.05 {
            meterLock.unlock()
            return
        }
        lastMeterEmitTime = now
        meterLock.unlock()

        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return
        }
        let asbd = asbdPtr.pointee
        let channels = max(1, Int(asbd.mChannelsPerFrame))
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0

        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        )
        guard status == kCMBlockBufferNoErr, let rawPtr = dataPointer, totalLength > 0 else { return }

        var leftSamples: [Float] = []
        var rightSamples: [Float] = []

        if isFloat {
            let floatCount = totalLength / MemoryLayout<Float>.stride
            let floatPtr = UnsafeRawPointer(rawPtr).bindMemory(to: Float.self, capacity: floatCount)
            if channels == 1 {
                leftSamples = Array(UnsafeBufferPointer(start: floatPtr, count: floatCount))
                rightSamples = leftSamples
            } else if isNonInterleaved {
                let perChannel = floatCount / channels
                leftSamples = Array(UnsafeBufferPointer(start: floatPtr, count: perChannel))
                rightSamples = Array(UnsafeBufferPointer(start: floatPtr.advanced(by: perChannel), count: perChannel))
            } else {
                let frameCount = floatCount / channels
                leftSamples = [Float](repeating: 0, count: frameCount)
                rightSamples = [Float](repeating: 0, count: frameCount)
                for i in 0..<frameCount {
                    leftSamples[i] = floatPtr[i * channels]
                    rightSamples[i] = floatPtr[i * channels + 1]
                }
            }
        } else {
            let int16Count = totalLength / MemoryLayout<Int16>.stride
            guard int16Count > 0 else { return }
            let int16Ptr = UnsafeRawPointer(rawPtr).bindMemory(to: Int16.self, capacity: int16Count)
            var floats = [Float](repeating: 0, count: int16Count)
            vDSP_vflt16(int16Ptr, 1, &floats, 1, vDSP_Length(int16Count))
            var scale: Float = 1.0 / 32768.0
            vDSP_vsmul(floats, 1, &scale, &floats, 1, vDSP_Length(int16Count))

            if channels == 1 {
                leftSamples = floats
                rightSamples = floats
            } else if isNonInterleaved {
                let perChannel = int16Count / channels
                leftSamples = Array(floats[0..<perChannel])
                rightSamples = Array(floats[perChannel..<(perChannel * 2)])
            } else {
                let frameCount = int16Count / channels
                leftSamples = [Float](repeating: 0, count: frameCount)
                rightSamples = [Float](repeating: 0, count: frameCount)
                for i in 0..<frameCount {
                    leftSamples[i] = floats[i * channels]
                    rightSamples[i] = floats[i * channels + 1]
                }
            }
        }

        guard !leftSamples.isEmpty, !rightSamples.isEmpty else { return }

        var lRMS: Float = 0, rRMS: Float = 0
        var lPeak: Float = 0, rPeak: Float = 0

        vDSP_rmsqv(leftSamples, 1, &lRMS, vDSP_Length(leftSamples.count))
        vDSP_rmsqv(rightSamples, 1, &rRMS, vDSP_Length(rightSamples.count))
        vDSP_maxmgv(leftSamples, 1, &lPeak, vDSP_Length(leftSamples.count))
        vDSP_maxmgv(rightSamples, 1, &rPeak, vDSP_Length(rightSamples.count))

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
}
