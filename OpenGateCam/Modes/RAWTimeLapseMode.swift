import AVFoundation
import Foundation
import SwiftUI
import UIKit

// MARK: - True 12-bit Bayer RAW Time-Lapse Engine (Zero Apple ISP Denoise / Sharpening!)

final class RAWTimeLapseEngine: NSObject, ObservableObject {
    @Published var selectedLens: CameraLens = .wide
    @Published var intervalSeconds: Double = 2.0
    @Published var isExposureLocked: Bool = true
    @Published var isCapturing: Bool = false
    @Published var capturedFrames: Int = 0
    @Published var currentFolderName: String = ""
    @Published var rawAvailable: Bool = false
    @Published var statusMessage: String = "Siap 12-bit Bayer RAW DNG Time-Lapse"
    @Published var errorMessage: String?

    let session = AVCaptureSession()
    let previewLayer = AVCaptureVideoPreviewLayer()

    private let sessionQueue = DispatchQueue(label: "com.opengatecam.rawtl.session", qos: .userInitiated)
    private let photoOutput = AVCapturePhotoOutput()
    private var currentDevice: AVCaptureDevice?
    private var captureTimer: Timer?
    private var activeFolderURL: URL?
    private var inFlightCapture = false

    private let clipStore: ClipStore

    init(clipStore: ClipStore) {
        self.clipStore = clipStore
        super.init()
        previewLayer.session = session
        previewLayer.videoGravity = .resizeAspect
    }

    func start() {
        configureSession(lens: selectedLens)
    }

    func stop() {
        stopTimeLapse()
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    func switchLens(_ lens: CameraLens) {
        guard !isCapturing else { return }
        selectedLens = lens
        configureSession(lens: lens)
    }

    private func configureSession(lens: CameraLens) {
        let orient = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.interfaceOrientation ?? .landscapeRight
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning { self.session.stopRunning() }

            self.session.beginConfiguration()
            self.session.sessionPreset = .photo
            for inp in self.session.inputs { self.session.removeInput(inp) }
            for out in self.session.outputs { self.session.removeOutput(out) }

            guard let device = lens.physicalDevice(),
                  let input = try? AVCaptureDeviceInput(device: device),
                  self.session.canAddInput(input) else {
                self.session.commitConfiguration()
                DispatchQueue.main.async {
                    self.errorMessage = "Lensa \(lens.label) tidak tersedia."
                }
                return
            }

            self.session.addInput(input)
            self.currentDevice = device

            if self.session.canAddOutput(self.photoOutput) {
                self.session.addOutput(self.photoOutput)
                self.photoOutput.maxPhotoQualityPrioritization = .quality
            }

            if let conn = self.previewLayer.connection {
                let angle = CameraEngine.rotationAngle(for: orient, isFront: lens.isFront)
                if conn.isVideoRotationAngleSupported(angle) { conn.videoRotationAngle = angle }
            }

            self.session.commitConfiguration()
            self.session.startRunning()

            let hasRAW = !self.photoOutput.availableRawPhotoPixelFormatTypes.isEmpty
            DispatchQueue.main.async {
                if let conn = self.previewLayer.connection {
                    let angle = CameraEngine.rotationAngle(for: orient, isFront: lens.isFront)
                    if conn.isVideoRotationAngleSupported(angle) { conn.videoRotationAngle = angle }
                }
                self.rawAvailable = hasRAW
                if hasRAW {
                    self.errorMessage = nil
                    self.statusMessage = "12-bit Bayer RAW DNG Siap (\(lens.focalLengthLabel) • 100% Tanpa ISP Denoise)"
                } else {
                    self.errorMessage = "Lensa \(lens.focalLengthLabel) tidak mendukung Bayer RAW di iPhone 11 Pro (pakai 26mm atau 52mm)."
                }
            }
        }
    }

    func toggleTimeLapse() {
        if isCapturing { stopTimeLapse() } else { startTimeLapse() }
    }

    private func startTimeLapse() {
        guard rawAvailable, !isCapturing else { return }

        let folderName = "RAW_TL_\(Int(Date().timeIntervalSince1970) % 100000)"
        let folderURL = clipStore.clipsDirectoryURL.appendingPathComponent(folderName, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        } catch {
            errorMessage = "Gagal membuat folder DNG: \(error.localizedDescription)"
            return
        }

        activeFolderURL = folderURL
        currentFolderName = folderName
        capturedFrames = 0
        isCapturing = true
        statusMessage = "Capturing 12-bit DNG → Clips/\(folderName)/"

        if isExposureLocked {
            lockExposureAndWB()
        }

        fireSingleRAWFrame()
        captureTimer?.invalidate()
        captureTimer = Timer.scheduledTimer(withTimeInterval: intervalSeconds, repeats: true) { [weak self] _ in
            self?.fireSingleRAWFrame()
        }
    }

    private func stopTimeLapse() {
        captureTimer?.invalidate()
        captureTimer = nil
        if isCapturing {
            isCapturing = false
            unlockExposureAndWB()
            statusMessage = "Selesai: \(capturedFrames) file DNG di Clips/\(currentFolderName)/"
        }
    }

    private func lockExposureAndWB() {
        sessionQueue.async { [weak self] in
            guard let device = self?.currentDevice else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                if device.isExposureModeSupported(.locked) { device.exposureMode = .locked }
                if device.isWhiteBalanceModeSupported(.locked) { device.whiteBalanceMode = .locked }
            } catch {}
        }
    }

    private func unlockExposureAndWB() {
        sessionQueue.async { [weak self] in
            guard let device = self?.currentDevice else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
                if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { device.whiteBalanceMode = .continuousAutoWhiteBalance }
            } catch {}
        }
    }

    private func fireSingleRAWFrame() {
        sessionQueue.async { [weak self] in
            guard let self, !self.inFlightCapture else { return }
            guard let rawType = self.photoOutput.availableRawPhotoPixelFormatTypes.first else { return }
            self.inFlightCapture = true

            let settings = AVCapturePhotoSettings(rawPixelFormatType: rawType)
            settings.photoQualityPrioritization = .speed
            self.photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }
}

extension RAWTimeLapseEngine: AVCapturePhotoCaptureDelegate {
    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        defer {
            sessionQueue.async { [weak self] in self?.inFlightCapture = false }
        }
        guard error == nil,
              let folder = activeFolderURL,
              let dngData = photo.fileDataRepresentation() else {
            return
        }

        let nextIdx = capturedFrames + 1
        let fileName = String(format: "FRAME_%05d.dng", nextIdx)
        let dest = folder.appendingPathComponent(fileName)
        do {
            try dngData.write(to: dest, options: .atomic)
            DispatchQueue.main.async {
                self.capturedFrames = nextIdx
            }
        } catch {}
    }
}

// MARK: - True 12-bit Bayer RAW Time-Lapse View

struct RAWTimeLapseView: View {
    @StateObject private var engine: RAWTimeLapseEngine
    let onClose: () -> Void

    private let intervals: [Double] = [1.0, 2.0, 3.0, 5.0, 10.0, 15.0]

    init(clipStore: ClipStore, onClose: @escaping () -> Void) {
        _engine = StateObject(wrappedValue: RAWTimeLapseEngine(clipStore: clipStore))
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
                    .disabled(engine.isCapturing)

                    Text("12-BIT BAYER RAW DNG TIME-LAPSE")
                        .font(.system(size: 11, weight: .heavy, design: .monospaced))
                        .foregroundColor(.orange)

                    Spacer()

                    // Lens Picker (26mm Wide / 52mm Tele support Bayer RAW on iPhone 11 Pro)
                    HStack(spacing: 4) {
                        ForEach([CameraLens.wide, .telephoto], id: \.self) { lens in
                            Button {
                                engine.switchLens(lens)
                            } label: {
                                Text(lens.focalLengthLabel)
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundColor(engine.selectedLens == lens ? .black : .white)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .background(engine.selectedLens == lens ? Color.orange : Color.white.opacity(0.12))
                                    .clipShape(RoundedRectangle(cornerRadius: 5))
                            }
                            .disabled(engine.isCapturing)
                        }
                    }

                    // Interval Picker
                    HStack(spacing: 3) {
                        ForEach(intervals, id: \.self) { sec in
                            Button {
                                engine.intervalSeconds = sec
                            } label: {
                                Text("\(Int(sec))s")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundColor(engine.intervalSeconds == sec ? .black : .white)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 5)
                                    .background(engine.intervalSeconds == sec ? Color.cyan : Color.white.opacity(0.12))
                                    .clipShape(RoundedRectangle(cornerRadius: 5))
                            }
                            .disabled(engine.isCapturing)
                        }
                    }

                    Button {
                        engine.isExposureLocked.toggle()
                    } label: {
                        Text(engine.isExposureLocked ? "AE/WB LOCK" : "AE AUTO")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundColor(engine.isExposureLocked ? .black : .white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 5)
                            .background(engine.isExposureLocked ? Color.yellow : Color.white.opacity(0.14))
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                    }
                    .disabled(engine.isCapturing)
                }
                .padding(.horizontal, 12)
                .padding(.top, 6)

                // Live Preview
                ZStack(alignment: .topLeading) {
                    PreviewLayerHostView(previewLayer: engine.previewLayer)
                        .clipShape(RoundedRectangle(cornerRadius: 10))

                    HStack(spacing: 8) {
                        Text("DNG FRAMES: \(engine.capturedFrames)")
                            .font(.system(size: 11, weight: .heavy, design: .monospaced))
                            .foregroundColor(.black)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.orange)
                            .clipShape(Capsule())

                        Text(String(format: "24p OUT: %.1fs", Double(engine.capturedFrames) / 24.0))
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .foregroundColor(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.black.opacity(0.65))
                            .clipShape(Capsule())
                    }
                    .padding(10)
                }
                .padding(.horizontal, 12)

                // Bottom Bar
                HStack {
                    Text(engine.errorMessage ?? engine.statusMessage)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundColor(engine.errorMessage != nil ? .red : .white.opacity(0.85))
                        .lineLimit(1)

                    Spacer()

                    Button {
                        engine.toggleTimeLapse()
                    } label: {
                        ZStack {
                            Circle().stroke(Color.white, lineWidth: 2.5).frame(width: 44, height: 44)
                            if engine.isCapturing {
                                RoundedRectangle(cornerRadius: 4).fill(Color.orange).frame(width: 18, height: 18)
                            } else {
                                Circle().fill(Color.orange).frame(width: 32, height: 32)
                            }
                        }
                    }
                    .disabled(!engine.rawAvailable)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }
        }
        .onAppear { engine.start() }
        .onDisappear { engine.stop() }
    }
}
