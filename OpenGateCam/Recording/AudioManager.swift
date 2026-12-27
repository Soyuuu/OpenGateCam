import Accelerate
import AVFoundation
import CoreMedia
import Foundation
import QuartzCore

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
}

struct AudioMeterLevels: Equatable, Sendable {
    let leftRMSdB: Float
    let rightRMSdB: Float
    let leftPeakdB: Float
    let rightPeakdB: Float
    let isClipping: Bool

    static let silence = AudioMeterLevels(
        leftRMSdB: -60,
        rightRMSdB: -60,
        leftPeakdB: -60,
        rightPeakdB: -60,
        isClipping: false
    )
}

// MARK: - AudioManager (Route Picker + Hot-Plug Protection + vDSP Stereo RMS/Peak)

final class AudioManager {
    private let session = AVAudioSession.sharedInstance()
    private let meterLock = NSLock()
    private var lastMeterEmitTime: CFTimeInterval = 0
    private var gainTrimDB: Float = 0.0

    var onMeterUpdate: ((AudioMeterLevels) -> Void)?
    var onRouteChanged: (([AudioInputOption], String, [AudioDataSourceOption], Int?, String?) -> Void)?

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
            // Non-fatal; mic may be denied
        }
        emitCurrentRoutes(hotPlugWarning: nil)
    }

    func setGainTrimDB(_ db: Float) {
        meterLock.lock()
        gainTrimDB = min(max(db, -18.0), 18.0)
        meterLock.unlock()

        if session.isInputGainSettable {
            // Map -18..+18 dB around nominal 0.75 hardware gain
            let normalized = min(max(0.75 + (db / 36.0), 0.05), 1.0)
            try? session.setInputGain(normalized)
        }
    }

    func selectInput(uid: String) {
        guard let port = session.availableInputs?.first(where: { $0.uid == uid }) else { return }
        try? session.setPreferredInput(port)
        emitCurrentRoutes(hotPlugWarning: nil)
    }

    func selectDataSource(id: Int) {
        guard let activeInput = session.currentRoute.inputs.first,
              let ds = activeInput.dataSources?.first(where: { $0.dataSourceID.intValue == id }) else {
            return
        }
        try? activeInput.setPreferredDataSource(ds)
        emitCurrentRoutes(hotPlugWarning: nil)
    }

    func refreshRoutes() {
        emitCurrentRoutes(hotPlugWarning: nil)
    }

    // MARK: - Hot-Plug Protection (SPEC 7.2)

    @objc private func handleRouteChange(_ notification: Notification) {
        let reasonValue = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
        let reason = reasonValue.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))

        var warning: String?
        if reason == .oldDeviceUnavailable {
            // External mic unplugged -> fall back smoothly to built-in mic without stopping recording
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
        let activeName = currentInput?.portName ?? "iPhone Microphone"
        let activeDSName = currentInput?.selectedDataSource?.dataSourceName
        let displayLabel = activeDSName != nil && currentInput?.portType == .builtInMic
            ? "iPhone Mic (\(activeDSName!))"
            : activeName

        let dataSources = (currentInput?.dataSources ?? []).map { ds in
            AudioDataSourceOption(
                id: ds.dataSourceID.intValue,
                name: ds.dataSourceName,
                polarPattern: ds.selectedPolarPattern?.rawValue
            )
        }
        let selectedDSID = currentInput?.selectedDataSource?.dataSourceID.intValue

        DispatchQueue.main.async { [weak self] in
            self?.onRouteChanged?(inputs, displayLabel, dataSources, selectedDSID, hotPlugWarning)
        }
    }

    // MARK: - Real-Time Stereo VU Metering via Accelerate/vDSP (Int16 & Float32)

    func processAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        let now = CACurrentMediaTime()
        meterLock.lock()
        let trimDB = gainTrimDB
        if now - lastMeterEmitTime < 0.05 { // ~20 Hz UI updates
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
            // Standard Int16 PCM -> normalize to [-1.0, 1.0] via vDSP_vflt16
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
            isClipping: lPeakDB >= -0.5 || rPeakDB >= -0.5
        )

        DispatchQueue.main.async { [weak self] in
            self?.onMeterUpdate?(levels)
        }
    }
}
