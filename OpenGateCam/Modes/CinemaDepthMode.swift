import AVFoundation
import CoreImage
import CoreMedia
import Foundation
import Metal
import SwiftUI
import UIKit
import VideoToolbox

// MARK: - Cinema Depth Visual Mode (Dedicated 16:9 1080p 30fps Stereo Disparity Mode)

enum CinemaDepthDisplayMode: String, CaseIterable, Identifiable, Sendable {
    case bokeh
    case depthMap

    var id: String { rawValue }

    var label: String {
        switch self {
        case .bokeh: return "Bokeh (f/Stop)"
        case .depthMap: return "Depth Map Assist"
        }
    }
}

// MARK: - Cinema Depth 1080p Engine (builtInDualCamera 26mm + 52mm Stereo Disparity)

final class CinemaDepthEngine: NSObject, ObservableObject {
    @Published var displayMode: CinemaDepthDisplayMode = .bokeh
    @Published var apertureFStop: Double = 2.0 // f/1.4 (strongest) .. f/8.0 (subtle)
    @Published var focusDepthNormalized: Double = 0.65 // 0.0 (far) .. 1.0 (near disparity)
    @Published var isRunning: Bool = false
    @Published var isRecording: Bool = false
    @Published var recordingDuration: TimeInterval = 0
    @Published var previewImage: CGImage?
    @Published var statusMessage: String = "Cinema Depth 1080p • Dual Camera Stereo Disparity"
    @Published var errorMessage: String?

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.opengatecam.depth.session", qos: .userInitiated)
    private let syncQueue = DispatchQueue(label: "com.opengatecam.depth.sync", qos: .userInteractive)

    private let videoOutput = AVCaptureVideoDataOutput()
    private let depthOutput = AVCaptureDepthDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private var synchronizer: AVCaptureDataOutputSynchronizer?
    private var dualDevice: AVCaptureDevice?

    private let ciContext: CIContext
    private let stateLock = NSLock()
    private var currentDisplayMode: CinemaDepthDisplayMode = .bokeh
    private var currentBlurRadius: Double = 14.0
    private var currentFocusDisparity: Double = 0.65

    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var audioInput: AVAssetWriterInput?
    private var isWritingFlag = false
    private var hasStartedSession = false
    private var recordingTimer: Timer?
    private var recordingStartDate: Date?
    private var activeClipName: String = ""

    private let clipStore: ClipStore

    init(clipStore: ClipStore) {
        self.clipStore = clipStore
        if let mtl = MTLCreateSystemDefaultDevice() {
            self.ciContext = CIContext(mtlDevice: mtl, options: [.cacheIntermediates: false])
        } else {
            self.ciContext = CIContext(options: [.cacheIntermediates: false])
        }
        super.init()
        session.automaticallyConfiguresApplicationAudioSession = false
    }

    func updateParameters(mode: CinemaDepthDisplayMode, fStop: Double, focusDepth: Double) {
        displayMode = mode
        apertureFStop = fStop
        focusDepthNormalized = focusDepth

        // Map f/1.4 -> 22px blur down to f/8.0 -> 3px blur
        let normalizedOpen = max(0.0, min(1.0, (8.0 - fStop) / (8.0 - 1.4)))
        let radius = 3.0 + normalizedOpen * 19.0

        stateLock.lock()
        currentDisplayMode = mode
        currentBlurRadius = radius
        currentFocusDisparity = focusDepth
        stateLock.unlock()
    }

    func start() {
        updateParameters(mode: displayMode, fStop: apertureFStop, focusDepth: focusDepthNormalized)
        let orient = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.interfaceOrientation ?? .landscapeRight
        sessionQueue.async { [weak self] in
            self?.configureAndStartLocked(orientation: orient)
        }
    }

    func stop() {
        if isRecording { stopRecording() }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning { self.session.stopRunning() }
            DispatchQueue.main.async { self.isRunning = false }
        }
    }

    func tapToFocus(normalizedPoint: CGPoint) {
        sessionQueue.async { [weak self] in
            guard let device = self?.dualDevice else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = normalizedPoint
                    if device.isFocusModeSupported(.continuousAutoFocus) {
                        device.focusMode = .continuousAutoFocus
                    }
                }
            } catch {}
        }
    }

    private func configureAndStartLocked(orientation: UIInterfaceOrientation) {
        if session.isRunning { session.stopRunning() }

        session.beginConfiguration()
        session.sessionPreset = .hd1920x1080
        for inp in session.inputs { session.removeInput(inp) }
        for out in session.outputs { session.removeOutput(out) }

        guard let device = AVCaptureDevice.default(.builtInDualCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            session.commitConfiguration()
            DispatchQueue.main.async {
                self.errorMessage = "Dual Camera (26mm + 52mm) stereo depth tidak tersedia di perangkat ini."
            }
            return
        }

        session.addInput(input)
        dualDevice = device

        // Pick 1080p format that supports depth data
        let depthCapableFormats = device.formats.filter { !$0.supportedDepthDataFormats.isEmpty }
        let chosenFormat = depthCapableFormats.first { fmt in
            let d = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
            return d.width == 1920 && d.height == 1080
        } ?? depthCapableFormats.first

        if let fmt = chosenFormat {
            do {
                try device.lockForConfiguration()
                device.activeFormat = fmt
                if let depthFmt = fmt.supportedDepthDataFormats.first(where: {
                    CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_DisparityFloat16 ||
                    CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_DisparityFloat32
                }) ?? fmt.supportedDepthDataFormats.first {
                    device.activeDepthDataFormat = depthFmt
                }
                let (dur, _) = FormatCatalog.clampedFrameDuration(for: 30.0, in: fmt)
                device.activeVideoMinFrameDuration = dur
                device.activeVideoMaxFrameDuration = dur
                device.unlockForConfiguration()
            } catch {}
        }

        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }

        depthOutput.isFilteringEnabled = true
        depthOutput.alwaysDiscardsLateDepthData = true
        if session.canAddOutput(depthOutput) { session.addOutput(depthOutput) }

        let angle = CameraEngine.rotationAngle(for: orientation, isFront: false)
        if let vConn = videoOutput.connection(with: .video), vConn.isVideoRotationAngleSupported(angle) {
            vConn.videoRotationAngle = angle
        }
        if let dConn = depthOutput.connection(with: .depthData) {
            dConn.isEnabled = true
            if dConn.isVideoRotationAngleSupported(angle) { dConn.videoRotationAngle = angle }
        }

        if let audioDev = AVCaptureDevice.default(for: .audio),
           let aInput = try? AVCaptureDeviceInput(device: audioDev),
           session.canAddInput(aInput) {
            session.addInput(aInput)
            audioOutput.setSampleBufferDelegate(self, queue: syncQueue)
            if session.canAddOutput(audioOutput) { session.addOutput(audioOutput) }
        }

        synchronizer = AVCaptureDataOutputSynchronizer(dataOutputs: [videoOutput, depthOutput])
        synchronizer?.setDelegate(self, queue: syncQueue)

        session.commitConfiguration()
        session.startRunning()

        DispatchQueue.main.async {
            self.errorMessage = nil
            self.isRunning = self.session.isRunning
        }
    }

    // MARK: - 1080p 30fps Recording with Live Stereo Bokeh

    func toggleRecording() {
        if isRecording { stopRecording() } else { startRecording() }
    }

    private func startRecording() {
        guard isRunning, !isRecording else { return }

        let clip = clipStore.allocateNextClip(container: .mov)
        activeClipName = clip.fileName
        try? FileManager.default.removeItem(at: clip.videoURL)

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: 1920,
            AVVideoHeightKey: 1080,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 35_000_000,
                AVVideoExpectedSourceFrameRateKey: 30.0,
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
            let w = try AVAssetWriter(outputURL: clip.videoURL, fileType: .mov)
            w.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)

            let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            vIn.expectsMediaDataInRealTime = true
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 1920,
                kCVPixelBufferHeightKey as String: 1080
            ]
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vIn, sourcePixelBufferAttributes: attrs)
            if w.canAdd(vIn) { w.add(vIn) }

            let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            aIn.expectsMediaDataInRealTime = true
            if w.canAdd(aIn) { w.add(aIn) }

            guard w.startWriting() else {
                errorMessage = "Gagal memulai Cinema Depth writer."
                return
            }

            stateLock.lock()
            writer = w
            videoInput = vIn
            pixelBufferAdaptor = adaptor
            audioInput = aIn
            hasStartedSession = false
            isWritingFlag = true
            stateLock.unlock()

            isRecording = true
            recordingDuration = 0
            recordingStartDate = Date()
            statusMessage = "REC Cinema Depth 1080p: \(clip.fileName)"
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

        stateLock.lock()
        isWritingFlag = false
        let w = writer; let vIn = videoInput; let aIn = audioInput; let started = hasStartedSession
        writer = nil; videoInput = nil; pixelBufferAdaptor = nil; audioInput = nil; hasStartedSession = false
        stateLock.unlock()

        let name = activeClipName
        if let w, started {
            vIn?.markAsFinished()
            aIn?.markAsFinished()
            w.finishWriting { [weak self] in
                DispatchQueue.main.async {
                    self?.recordingDuration = 0
                    self?.statusMessage = "Tersimpan: \(name) (Cinema Depth 1080p)"
                }
            }
        } else {
            w?.cancelWriting()
        }
    }

    // MARK: - Core Image Real-Time Stereo Disparity Bokeh / Depth Map Renderer

    private func renderComposite(videoBuffer: CVPixelBuffer, depthData: AVDepthData?) -> CIImage {
        let baseImage = CIImage(cvPixelBuffer: videoBuffer)
        guard let depthData else { return baseImage }

        stateLock.lock()
        let mode = currentDisplayMode
        let blurRadius = currentBlurRadius
        let focusDisparity = currentFocusDisparity
        stateLock.unlock()

        let converted = depthData.converting(toDepthDataType: kCVPixelFormatType_DisparityFloat32)
        let depthMap = converted.depthDataMap
        let rawDepthCI = CIImage(cvPixelBuffer: depthMap)
        let scaleX = baseImage.extent.width / max(rawDepthCI.extent.width, 1.0)
        let scaleY = baseImage.extent.height / max(rawDepthCI.extent.height, 1.0)
        let scaledDepth = rawDepthCI.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))

        if mode == .depthMap {
            let colorize = CIFilter(name: "CIFalseColor")
            colorize?.setValue(scaledDepth, forKey: kCIInputImageKey)
            colorize?.setValue(CIColor(red: 0.05, green: 0.12, blue: 0.42), forKey: "inputColor0")
            colorize?.setValue(CIColor(red: 1.0, green: 0.88, blue: 0.25), forKey: "inputColor1")
            return colorize?.outputImage?.cropped(to: baseImage.extent) ?? baseImage
        }

        // Smooth foreground/background depth mask centered around `focusDisparity`
        let slope: CGFloat = 3.5
        let bias: CGFloat = CGFloat(-focusDisparity * 3.5 + 0.5)
        let maskFilter = CIFilter(name: "CIColorMatrix")
        maskFilter?.setValue(scaledDepth, forKey: kCIInputImageKey)
        maskFilter?.setValue(CIVector(x: slope, y: 0, z: 0, w: 0), forKey: "inputRVector")
        maskFilter?.setValue(CIVector(x: slope, y: 0, z: 0, w: 0), forKey: "inputGVector")
        maskFilter?.setValue(CIVector(x: slope, y: 0, z: 0, w: 0), forKey: "inputBVector")
        maskFilter?.setValue(CIVector(x: bias, y: bias, z: bias, w: 0), forKey: "inputBiasVector")

        let clampedMask = maskFilter?.outputImage?.applyingFilter("CIColorClamp", parameters: [
            "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 1),
            "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)
        ]) ?? scaledDepth

        let blurred = baseImage
            .clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: blurRadius])
            .cropped(to: baseImage.extent)

        let blend = CIFilter(name: "CIBlendWithMask")
        blend?.setValue(baseImage, forKey: kCIInputImageKey)
        blend?.setValue(blurred, forKey: kCIInputBackgroundImageKey)
        blend?.setValue(clampedMask, forKey: kCIInputMaskImageKey)

        return blend?.outputImage?.cropped(to: baseImage.extent) ?? baseImage
    }
}

extension CinemaDepthEngine: AVCaptureDataOutputSynchronizerDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func dataOutputSynchronizer(
        _ synchronizer: AVCaptureDataOutputSynchronizer,
        didOutput synchronizedDataCollection: AVCaptureSynchronizedDataCollection
    ) {
        guard let syncedVideo = synchronizedDataCollection.synchronizedData(for: videoOutput) as? AVCaptureSynchronizedSampleBufferData,
              !syncedVideo.sampleBufferWasDropped,
              let videoBuffer = CMSampleBufferGetImageBuffer(syncedVideo.sampleBuffer) else {
            return
        }

        let syncedDepth = synchronizedDataCollection.synchronizedData(for: depthOutput) as? AVCaptureSynchronizedDepthData
        let depthData = (syncedDepth?.depthDataWasDropped == false) ? syncedDepth?.depthData : nil

        let outputCI = renderComposite(videoBuffer: videoBuffer, depthData: depthData)
        let pts = CMSampleBufferGetPresentationTimeStamp(syncedVideo.sampleBuffer)

        // Write 1080p frame if recording
        stateLock.lock()
        let writing = isWritingFlag
        let w = writer
        let vIn = videoInput
        let adaptor = pixelBufferAdaptor
        if writing, let w, let vIn, let adaptor, w.status == .writing, vIn.isReadyForMoreMediaData, let pool = adaptor.pixelBufferPool {
            var dst: CVPixelBuffer?
            if CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dst) == kCVReturnSuccess, let dstBuf = dst {
                ciContext.render(outputCI, to: dstBuf)
                if !hasStartedSession {
                    w.startSession(atSourceTime: pts)
                    hasStartedSession = true
                }
                adaptor.append(dstBuf, withPresentationTime: pts)
            }
        }
        stateLock.unlock()

        // Downscaled preview image for smooth 30fps SwiftUI viewport
        let previewScale = 720.0 / max(outputCI.extent.height, 1.0)
        let previewCI = outputCI.transformed(by: CGAffineTransform(scaleX: previewScale, y: previewScale))
        if let cg = ciContext.createCGImage(previewCI, from: previewCI.extent) {
            DispatchQueue.main.async { [weak self] in
                self?.previewImage = cg
            }
        }
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard output === audioOutput else { return }
        stateLock.lock()
        defer { stateLock.unlock() }
        if isWritingFlag, hasStartedSession, let w = writer, let aIn = audioInput, w.status == .writing, aIn.isReadyForMoreMediaData {
            aIn.append(sampleBuffer)
        }
    }
}

// MARK: - Dedicated Cinema Depth 1080p View

struct CinemaDepthView: View {
    @StateObject private var engine: CinemaDepthEngine
    let onClose: () -> Void

    init(clipStore: ClipStore, onClose: @escaping () -> Void) {
        _engine = StateObject(wrappedValue: CinemaDepthEngine(clipStore: clipStore))
        self.onClose = onClose
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 8) {
                // Top Controls
                HStack(spacing: 8) {
                    Button {
                        engine.stop()
                        onClose()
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

                    Text("CINEMA DEPTH 1080p 16:9 (26mm+52mm)")
                        .font(.system(size: 10.5, weight: .heavy, design: .monospaced))
                        .foregroundColor(.yellow)

                    Spacer()

                    HStack(spacing: 4) {
                        ForEach(CinemaDepthDisplayMode.allCases) { m in
                            Button {
                                engine.updateParameters(mode: m, fStop: engine.apertureFStop, focusDepth: engine.focusDepthNormalized)
                            } label: {
                                Text(m.label)
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundColor(engine.displayMode == m ? .black : .white)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .background(engine.displayMode == m ? Color.yellow : Color.white.opacity(0.14))
                                    .clipShape(RoundedRectangle(cornerRadius: 5))
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 6)

                // Live Bokeh / Depth Map Viewport
                GeometryReader { geo in
                    ZStack {
                        if let cg = engine.previewImage {
                            Image(decorative: cg, scale: 1.0)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                                .onTapGesture { loc in
                                    let pt = CGPoint(
                                        x: min(max(loc.x / max(geo.size.width, 1), 0), 1),
                                        y: min(max(loc.y / max(geo.size.height, 1), 0), 1)
                                    )
                                    engine.tapToFocus(normalizedPoint: pt)
                                }
                        } else {
                            ProgressView("Memulai Stereo Depth Camera...")
                                .tint(.yellow)
                        }
                    }
                }
                .padding(.horizontal, 12)

                // Bottom Controls: Aperture f/Stop + Focus Plane + Record
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(format: "APERTURE f/%.1f", engine.apertureFStop))
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundColor(.yellow)
                        Slider(
                            value: Binding(
                                get: { engine.apertureFStop },
                                set: { engine.updateParameters(mode: engine.displayMode, fStop: $0, focusDepth: engine.focusDepthNormalized) }
                            ),
                            in: 1.4...8.0,
                            step: 0.2
                        )
                        .tint(.yellow)
                        .frame(width: 130)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(format: "DEPTH PLANE %.0f%%", engine.focusDepthNormalized * 100.0))
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundColor(.cyan)
                        Slider(
                            value: Binding(
                                get: { engine.focusDepthNormalized },
                                set: { engine.updateParameters(mode: engine.displayMode, fStop: engine.apertureFStop, focusDepth: $0) }
                            ),
                            in: 0.1...0.95,
                            step: 0.02
                        )
                        .tint(.cyan)
                        .frame(width: 130)
                    }

                    Spacer()

                    if let err = engine.errorMessage {
                        Text(err)
                            .font(.caption2)
                            .foregroundColor(.red)
                            .lineLimit(1)
                    }

                    Text(formatDuration(engine.recordingDuration))
                        .font(.system(size: 15, weight: .bold, design: .monospaced))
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
