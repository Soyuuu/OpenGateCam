import CoreMedia
import Foundation
import simd

// MARK: - GCSV Sidecar Mode (Anti Double-Stabilization)

enum GCSVMode: String, CaseIterable, Identifiable, Sendable {
    case auto
    case alwaysOn
    case off

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "Auto (Default)"
        case .alwaysOn: return "Always On"
        case .off: return "Off"
        }
    }

    func shouldRecord(liveEISActive: Bool) -> Bool {
        switch self {
        case .auto: return !liveEISActive
        case .alwaysOn: return true
        case .off: return false
        }
    }
}

// MARK: - Rolling Shutter Readout Direction

enum ReadoutDirection: Int, CaseIterable, Identifiable, Codable, Sendable {
    case topToBottom = 0
    case bottomToTop = 1
    case leftToRight = 2
    case rightToLeft = 3

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .topToBottom: return "0: Top → Bottom (iPhone Landscape Right)"
        case .bottomToTop: return "1: Bottom → Top (iPhone Landscape Left)"
        case .leftToRight: return "2: Left → Right"
        case .rightToLeft: return "3: Right → Left"
        }
    }

    var gyroflowName: String {
        switch self {
        case .topToBottom: return "TopToBottom"
        case .bottomToTop: return "BottomToTop"
        case .leftToRight: return "LeftToRight"
        case .rightToLeft: return "RightToLeft"
        }
    }
}

// MARK: - Per-Lens Calibration (Persisted in UserDefaults)

struct GCSVLensCalibration: Codable, Equatable, Sendable {
    var readoutTimeMs: Double
    var readoutDirection: ReadoutDirection
    var orientation: String

    static let `default` = GCSVLensCalibration(
        readoutTimeMs: 10.5,
        readoutDirection: .topToBottom,
        orientation: "XYZ"
    )

    static func defaultFor(lens: CameraLens) -> GCSVLensCalibration {
        switch lens {
        case .ultraWide:
            return GCSVLensCalibration(readoutTimeMs: 10.5, readoutDirection: .topToBottom, orientation: "XYZ")
        case .wide:
            return GCSVLensCalibration(readoutTimeMs: 10.2, readoutDirection: .topToBottom, orientation: "XYZ")
        case .telephoto:
            return GCSVLensCalibration(readoutTimeMs: 10.5, readoutDirection: .topToBottom, orientation: "XYZ")
        case .front:
            return GCSVLensCalibration(readoutTimeMs: 12.0, readoutDirection: .topToBottom, orientation: "xYz")
        }
    }
}

// MARK: - Per-Clip Lens Optical Geometry (Captured from Hardware CameraIntrinsicMatrix)

struct GyroflowClipOpticalInfo: Sendable {
    let lens: CameraLens
    let captureWidth: Int
    let captureHeight: Int
    let outputWidth: Int
    let outputHeight: Int
    let fps: Double
    let horizontalFOVDegrees: Float
    let digitalZoomFactor: Double
    let intrinsicMatrix: simd_float3x3?
}

// MARK: - GCSVLogger (GYROFLOW IMU LOG v1.3 + Auto Per-Lens .gyroflow Project Sidecar)

final class GCSVLogger {
    private let writerQueue = DispatchQueue(label: "com.opengatecam.gcsv.writer", qos: .utility)

    private var fileHandle: FileHandle?
    private var targetURL: URL?
    private var targetGyroflowURL: URL?
    private var isLogging = false
    private var firstFramePTS: Double?
    private var lastWrittenMicros: Int64 = -1
    private var pendingLines: [String] = []
    private var pendingPreFirstFrameSamples: [IMUMotionSample] = []
    private var lastFlushTimestamp: Double = 0
    private var headerWritten = false

    private var currentVideoFileName: String = ""
    private var currentGCSVFileName: String = ""
    private var currentLensInfo: String = "26mm"
    private var currentCalibration: GCSVLensCalibration = .default
    private var currentOpticalInfo: GyroflowClipOpticalInfo?
    private var liveEISWasActive: Bool = false
    private var recordingLandscapeLeft: Bool = false
    private var resolvedOrientationForTake: String = "XYZ"
    private var resolvedDirectionForTake: ReadoutDirection = .topToBottom

    private weak var eisController: GyroEISController?

    private let prePostRollSeconds: Double = 0.220 // 220 ms clean tail

    init(eisController: GyroEISController) {
        self.eisController = eisController
    }

    // Use v3 key so earlier builds with `yXZ` / `.leftToRight` automatically migrate to verified `XYZ` + `.topToBottom` (0)!
    static func calibration(for lens: CameraLens) -> GCSVLensCalibration {
        let key = "opengatecam.gcsv.cal.v3.\(lens.rawValue)"
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode(GCSVLensCalibration.self, from: data) else {
            return GCSVLensCalibration.defaultFor(lens: lens)
        }
        return decoded
    }

    static func saveCalibration(_ cal: GCSVLensCalibration, for lens: CameraLens) {
        let key = "opengatecam.gcsv.cal.v3.\(lens.rawValue)"
        if let data = try? JSONEncoder().encode(cal) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    func beginSession(
        gcsvURL: URL,
        gyroflowURL: URL?,
        videoFileName: String,
        lens: CameraLens,
        opticalInfo: GyroflowClipOpticalInfo?,
        liveEISActive: Bool,
        isLandscapeLeft: Bool
    ) {
        let cal = Self.calibration(for: lens)
        writerQueue.async { [weak self] in
            guard let self else { return }
            self.closeFileHandleLocked()

            self.targetURL = gcsvURL
            self.targetGyroflowURL = gyroflowURL
            self.currentVideoFileName = videoFileName
            self.currentGCSVFileName = gcsvURL.lastPathComponent
            self.currentLensInfo = lens.focalLengthLabel
            self.currentCalibration = cal
            self.currentOpticalInfo = opticalInfo
            self.liveEISWasActive = liveEISActive
            self.recordingLandscapeLeft = isLandscapeLeft
            self.firstFramePTS = nil
            self.lastWrittenMicros = -1
            self.pendingLines.removeAll(keepingCapacity: true)
            self.pendingPreFirstFrameSamples.removeAll(keepingCapacity: true)
            self.headerWritten = false
            self.lastFlushTimestamp = 0

            FileManager.default.createFile(atPath: gcsvURL.path, contents: nil)
            self.fileHandle = try? FileHandle(forWritingTo: gcsvURL)
            self.isLogging = (self.fileHandle != nil)
        }
    }

    /// Anchors `t = 0` strictly to the exact first video frame host-clock PTS (`CMClockGetHostTimeClock()`),
    /// linearly interpolating the `t = 0` sample so there are zero duplicate timestamps.
    func markFirstVideoFrame(ptsSeconds: Double) {
        let recentSamples = eisController?.samples(
            from: ptsSeconds - 0.030,
            to: ptsSeconds + 0.060
        ) ?? []

        writerQueue.async { [weak self] in
            guard let self, self.isLogging, self.firstFramePTS == nil else { return }
            self.firstFramePTS = ptsSeconds
            self.writeHeaderLocked()

            var merged = recentSamples + self.pendingPreFirstFrameSamples
            self.pendingPreFirstFrameSamples.removeAll()
            merged.sort { $0.timestamp < $1.timestamp }

            // Deduplicate samples within 0.5 ms
            var unique: [IMUMotionSample] = []
            unique.reserveCapacity(merged.count)
            for s in merged {
                if let last = unique.last, abs(s.timestamp - last.timestamp) < 0.0005 {
                    continue
                }
                unique.append(s)
            }

            // Compute exact interpolated IMU sample at t = 0
            if let before = unique.last(where: { $0.timestamp <= ptsSeconds }),
               let after = unique.first(where: { $0.timestamp > ptsSeconds }),
               (after.timestamp - before.timestamp) > 1e-6 {
                let frac = (ptsSeconds - before.timestamp) / (after.timestamp - before.timestamp)
                let interp = IMUMotionSample(
                    timestamp: ptsSeconds,
                    quaternion: before.quaternion,
                    rotationRate: before.rotationRate + (after.rotationRate - before.rotationRate) * frac,
                    totalAcceleration: before.totalAcceleration + (after.totalAcceleration - before.totalAcceleration) * frac
                )
                self.pendingLines.append(Self.formatRow(tMicros: 0, sample: interp))
                self.lastWrittenMicros = 0
            } else if let nearest = unique.min(by: { abs($0.timestamp - ptsSeconds) < abs($1.timestamp - ptsSeconds) }) {
                self.pendingLines.append(Self.formatRow(tMicros: 0, sample: nearest))
                self.lastWrittenMicros = 0
            }

            for sample in unique where sample.timestamp > ptsSeconds {
                let tMicros = Int64(((sample.timestamp - ptsSeconds) * 1_000_000.0).rounded())
                // Skip samples within 1.5 ms of t=0 to avoid near-duplicate first row
                guard tMicros > max(self.lastWrittenMicros, 1500) else { continue }
                self.lastWrittenMicros = tMicros
                self.pendingLines.append(Self.formatRow(tMicros: tMicros, sample: sample))
            }
            self.flushLocked()
        }
    }

    func appendMotionSample(_ sample: IMUMotionSample) {
        writerQueue.async { [weak self] in
            guard let self, self.isLogging else { return }

            guard let anchor = self.firstFramePTS else {
                self.pendingPreFirstFrameSamples.append(sample)
                if self.pendingPreFirstFrameSamples.count > 120 {
                    self.pendingPreFirstFrameSamples.removeFirst(self.pendingPreFirstFrameSamples.count - 120)
                }
                return
            }

            let tMicros = Int64(((sample.timestamp - anchor) * 1_000_000.0).rounded())
            guard tMicros > self.lastWrittenMicros else { return }
            self.lastWrittenMicros = tMicros
            self.pendingLines.append(Self.formatRow(tMicros: tMicros, sample: sample))

            if sample.timestamp - self.lastFlushTimestamp >= 1.0 || self.pendingLines.count >= 100 {
                self.flushLocked()
                self.lastFlushTimestamp = sample.timestamp
            }
        }
    }

    func finishSessionWithPostRoll(completion: (() -> Void)? = nil) {
        writerQueue.asyncAfter(deadline: .now() + prePostRollSeconds) { [weak self] in
            guard let self else {
                completion?()
                return
            }
            if self.isLogging {
                self.flushLocked()
                self.isLogging = false
            }
            let wroteHeader = self.headerWritten
            let urlToClean = self.targetURL
            let gyroflowURL = self.targetGyroflowURL
            let optInfo = self.currentOpticalInfo
            let videoName = self.currentVideoFileName
            let gcsvName = self.currentGCSVFileName
            let ori = self.resolvedOrientationForTake
            let dir = self.resolvedDirectionForTake
            let readoutMs = self.currentCalibration.readoutTimeMs

            self.closeFileHandleLocked()
            self.pendingLines.removeAll()
            self.pendingPreFirstFrameSamples.removeAll()

            if !wroteHeader, let url = urlToClean {
                try? FileManager.default.removeItem(at: url)
            } else if wroteHeader, let gfURL = gyroflowURL, let info = optInfo {
                Self.writeGyroflowProjectSidecar(
                    to: gfURL,
                    videoFileName: videoName,
                    gcsvFileName: gcsvName,
                    opticalInfo: info,
                    imuOrientation: ori,
                    readoutTimeMs: readoutMs,
                    readoutDirection: dir
                )
            }

            DispatchQueue.main.async {
                completion?()
            }
        }
    }

    // MARK: - Formatting & Disk I/O

    private func writeHeaderLocked() {
        guard !headerWritten else { return }
        headerWritten = true

        var noteParts: [String] = ["iPhone 11 Pro Open Gate"]
        if liveEISWasActive { noteParts.append("[LIVE_EIS_ACTIVE]") }
        if let info = currentOpticalInfo {
            let (fx, fy, _, _) = Self.computeOutputCameraMatrix(info: info)
            noteParts.append(String(format: "fx=%.1f fy=%.1f", fx, fy))
        }
        let noteText = noteParts.joined(separator: " ")
        let unixTimestamp = Int64(Date().timeIntervalSince1970)
        let readoutStr = String(format: "%.2f", currentCalibration.readoutTimeMs)

        // Auto-flip X/Y signs between Landscape Right (XYZ) and Landscape Left (xyZ) (180° rotation around Z)
        let resolvedOrientation: String
        if recordingLandscapeLeft {
            switch currentCalibration.orientation {
            case "XYZ": resolvedOrientation = "xyZ"
            case "xyZ": resolvedOrientation = "XYZ"
            case "xYz": resolvedOrientation = "Xyz"
            case "Xyz": resolvedOrientation = "xYz"
            case "yXZ": resolvedOrientation = "YxZ"
            case "YxZ": resolvedOrientation = "yXZ"
            case "YXz": resolvedOrientation = "yxZ"
            case "yxZ": resolvedOrientation = "YXz"
            default: resolvedOrientation = currentCalibration.orientation
            }
        } else {
            resolvedOrientation = currentCalibration.orientation
        }
        self.resolvedOrientationForTake = resolvedOrientation

        // iPhone landscape sensor scans Top->Bottom (0) in Landscape Right and Bottom->Top (1) in Landscape Left
        let resolvedDirection: ReadoutDirection
        if recordingLandscapeLeft {
            switch currentCalibration.readoutDirection {
            case .topToBottom: resolvedDirection = .bottomToTop
            case .bottomToTop: resolvedDirection = .topToBottom
            case .leftToRight: resolvedDirection = .rightToLeft
            case .rightToLeft: resolvedDirection = .leftToRight
            }
        } else {
            resolvedDirection = currentCalibration.readoutDirection
        }
        self.resolvedDirectionForTake = resolvedDirection

        let header = """
        GYROFLOW IMU LOG
        version,1.3
        id,OpenGateCam
        orientation,\(resolvedOrientation)
        note,\(noteText)
        fwversion,iOS
        timestamp,\(unixTimestamp)
        vendor,Apple
        videofilename,\(currentVideoFileName)
        lens_info,\(currentLensInfo)
        frame_readout_time,\(readoutStr)
        frame_readout_direction,\(resolvedDirection.rawValue)
        tscale,0.000001
        gscale,0.00001
        ascale,0.00001
        t,gx,gy,gz,ax,ay,az\n
        """

        if let data = header.data(using: .utf8) {
            try? fileHandle?.write(contentsOf: data)
        }
    }

    private func flushLocked() {
        guard !pendingLines.isEmpty, let handle = fileHandle else { return }
        let chunk = pendingLines.joined(separator: "\n") + "\n"
        pendingLines.removeAll(keepingCapacity: true)
        if let data = chunk.data(using: .utf8) {
            try? handle.write(contentsOf: data)
        }
    }

    private func closeFileHandleLocked() {
        try? fileHandle?.synchronize()
        try? fileHandle?.close()
        fileHandle = nil
    }

    /// Formats a `.gcsv` row.
    /// NOTE: CoreMotion `gravity + userAcceleration` points DOWNWARD (`-1G` at rest), whereas Gyroflow's
    /// `horizon.rs` & standard physical IMUs expect proper acceleration UPWARD (`+1G` at rest),
    /// so accelerometer values are negated (`-ax, -ay, -az`) to keep Horizon Lock upright (`0°`)!
    private static func formatRow(tMicros: Int64, sample: IMUMotionSample) -> String {
        let gx = Int((sample.rotationRate.x * 100_000.0).rounded())
        let gy = Int((sample.rotationRate.y * 100_000.0).rounded())
        let gz = Int((sample.rotationRate.z * 100_000.0).rounded())
        let ax = Int((-sample.totalAcceleration.x * 100_000.0).rounded())
        let ay = Int((-sample.totalAcceleration.y * 100_000.0).rounded())
        let az = Int((-sample.totalAcceleration.z * 100_000.0).rounded())
        return "\(tMicros),\(gx),\(gy),\(gz),\(ax),\(ay),\(az)"
    }

    // MARK: - Auto Per-Lens `.gyroflow` Sidecar & Standalone Lens Profile `.json` Generator

    /// Computes exact `(fx, fy, cx, cy)` for the recorded output dimensions & digital zoom from Apple's hardware intrinsic matrix.
    static func computeOutputCameraMatrix(info: GyroflowClipOpticalInfo) -> (fx: Double, fy: Double, cx: Double, cy: Double) {
        let outW = Double(max(1, info.outputWidth))
        let outH = Double(max(1, info.outputHeight))
        let capW = Double(max(1, info.captureWidth))
        let capH = Double(max(1, info.captureHeight))
        let zoom = max(1.0, info.digitalZoomFactor)

        if let k = info.intrinsicMatrix, k.columns.0.x > 10.0, k.columns.1.y > 10.0 {
            let scaleX = outW / capW
            let scaleY = outH / capH
            let fx = Double(k.columns.0.x) * scaleX * zoom
            let fy = Double(k.columns.1.y) * scaleY * zoom
            let cx = outW * 0.5 + (Double(k.columns.2.x) * scaleX - outW * 0.5) * zoom
            let cy = outH * 0.5 + (Double(k.columns.2.y) * scaleY - outH * 0.5) * zoom
            return (fx, fy, cx, cy)
        }

        // Exact pinhole fallback from active format's hardware horizontal FOV
        let fovDeg = Double(max(20.0, min(135.0, info.horizontalFOVDegrees)))
        let f = (outW * 0.5) / tan((fovDeg * .pi / 180.0) * 0.5) * zoom
        return (f, f, outW * 0.5, outH * 0.5)
    }

    static func buildLensProfileDictionary(
        opticalInfo: GyroflowClipOpticalInfo,
        readoutTimeMs: Double,
        readoutDirection: ReadoutDirection
    ) -> [String: Any] {
        let (fx, fy, cx, cy) = computeOutputCameraMatrix(info: opticalInfo)
        let lensLabel = opticalInfo.lens.focalLengthLabel
        let fpsInt = Int((opticalInfo.fps * 1000.0).rounded())
        let isOIS = (opticalInfo.lens == .wide || opticalInfo.lens == .telephoto)
        let aspectLabel = (abs(Double(opticalInfo.outputWidth) / Double(max(1, opticalInfo.outputHeight)) - (4.0 / 3.0)) < 0.05)
            ? "4:3 Open Gate"
            : "16:9"
        let zoomSuffix = opticalInfo.digitalZoomFactor > 1.03
            ? " (\(Int((opticalInfo.lens.nativeFocalLengthMM * opticalInfo.digitalZoomFactor).rounded()))mm)"
            : ""

        let identifier = "apple-opengatecam-\(lensLabel.lowercased())-\(opticalInfo.outputWidth)x\(opticalInfo.outputHeight)@\(fpsInt)"
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd"
        let todayStr = dateFormatter.string(from: Date())

        var dict: [String: Any] = [
            "name": "Apple_OpenGateCam_\(lensLabel)\(zoomSuffix)_\(aspectLabel)_\(opticalInfo.outputWidth)x\(opticalInfo.outputHeight)",
            "note": isOIS ? "iPhone 11 Pro Hardware Intrinsics (OIS LPF 5Hz)" : "iPhone 11 Pro Hardware Intrinsics (No OIS)",
            "calibrated_by": "OpenGateCam Hardware Intrinsics",
            "camera_brand": "Apple",
            "camera_model": "OpenGateCam",
            "lens_model": "\(lensLabel)\(zoomSuffix)",
            "camera_setting": aspectLabel,
            "calib_dimension": ["w": opticalInfo.outputWidth, "h": opticalInfo.outputHeight],
            "orig_dimension": ["w": opticalInfo.outputWidth, "h": opticalInfo.outputHeight],
            "output_dimension": ["w": opticalInfo.outputWidth, "h": opticalInfo.outputHeight],
            "frame_readout_time": readoutTimeMs,
            "frame_readout_direction": readoutDirection.gyroflowName,
            "input_horizontal_stretch": 1.0,
            "input_vertical_stretch": 1.0,
            "num_images": 1,
            "fps": opticalInfo.fps,
            "official": false,
            "asymmetrical": false,
            "distortion_model": "opencv_fisheye",
            "fisheye_params": [
                "RMS_error": 0.0,
                "camera_matrix": [
                    [fx, 0.0, cx],
                    [0.0, fy, cy],
                    [0.0, 0.0, 1.0]
                ],
                "distortion_coeffs": [0.0, 0.0, 0.0, 0.0]
            ],
            "identifier": identifier,
            "calibrator_version": "1.6.1",
            "date": todayStr,
            "compatible_settings": [
                ["width": 4032, "height": 3024, "identifier": "apple-opengatecam-\(lensLabel.lowercased())-4032x3024@24000", "fps": 24.0],
                ["width": 4032, "height": 3024, "identifier": "apple-opengatecam-\(lensLabel.lowercased())-4032x3024@25000", "fps": 25.0],
                ["width": 4032, "height": 3024, "identifier": "apple-opengatecam-\(lensLabel.lowercased())-4032x3024@30000", "fps": 30.0],
                ["width": 3072, "height": 2304, "identifier": "apple-opengatecam-\(lensLabel.lowercased())-3072x2304@24000", "fps": 24.0],
                ["width": 3072, "height": 2304, "identifier": "apple-opengatecam-\(lensLabel.lowercased())-3072x2304@25000", "fps": 25.0],
                ["width": 3072, "height": 2304, "identifier": "apple-opengatecam-\(lensLabel.lowercased())-3072x2304@30000", "fps": 30.0],
                ["width": 2048, "height": 1536, "identifier": "apple-opengatecam-\(lensLabel.lowercased())-2048x1536@24000", "fps": 24.0],
                ["width": 2048, "height": 1536, "identifier": "apple-opengatecam-\(lensLabel.lowercased())-2048x1536@25000", "fps": 25.0],
                ["width": 2048, "height": 1536, "identifier": "apple-opengatecam-\(lensLabel.lowercased())-2048x1536@30000", "fps": 30.0],
                ["width": 3840, "height": 2160, "identifier": "apple-opengatecam-\(lensLabel.lowercased())-3840x2160@24000", "fps": 24.0],
                ["width": 3840, "height": 2160, "identifier": "apple-opengatecam-\(lensLabel.lowercased())-3840x2160@25000", "fps": 25.0],
                ["width": 3840, "height": 2160, "identifier": "apple-opengatecam-\(lensLabel.lowercased())-3840x2160@30000", "fps": 30.0],
                ["width": 3840, "height": 2160, "identifier": "apple-opengatecam-\(lensLabel.lowercased())-3840x2160@60000", "fps": 60.0],
                ["width": 1920, "height": 1080, "identifier": "apple-opengatecam-\(lensLabel.lowercased())-1920x1080@24000", "fps": 24.0],
                ["width": 1920, "height": 1080, "identifier": "apple-opengatecam-\(lensLabel.lowercased())-1920x1080@25000", "fps": 25.0],
                ["width": 1920, "height": 1080, "identifier": "apple-opengatecam-\(lensLabel.lowercased())-1920x1080@30000", "fps": 30.0],
                ["width": 1920, "height": 1080, "identifier": "apple-opengatecam-\(lensLabel.lowercased())-1920x1080@60000", "fps": 60.0]
            ]
        ]
        if isOIS {
            dict["gyro_lpf"] = 5.0
        }
        return dict
    }

    /// Writes a ready-to-open `.gyroflow` v4 project file next to `.mov` & `.gcsv` with exact per-lens hardware calibration_data!
    static func writeGyroflowProjectSidecar(
        to url: URL,
        videoFileName: String,
        gcsvFileName: String,
        opticalInfo: GyroflowClipOpticalInfo,
        imuOrientation: String,
        readoutTimeMs: Double,
        readoutDirection: ReadoutDirection
    ) {
        let isOIS = (opticalInfo.lens == .wide || opticalInfo.lens == .telephoto)
        let lensProfile = buildLensProfileDictionary(
            opticalInfo: opticalInfo,
            readoutTimeMs: readoutTimeMs,
            readoutDirection: readoutDirection
        )

        let project: [String: Any] = [
            "title": "Gyroflow data file",
            "version": 4,
            "app_version": "1.7.1",
            "videofile": videoFileName,
            "calibration_data": lensProfile,
            "stabilization": [
                "fov": 1.0,
                "method": "Default",
                "smoothing_params": [
                    ["name": "smoothness", "value": 0.45]
                ],
                "frame_readout_time": readoutTimeMs,
                "frame_readout_direction": readoutDirection.gyroflowName,
                "adaptive_zoom_window": 4.0,
                "adaptive_zoom_method": 1,
                "lens_correction_amount": 0.0,
                "max_zoom": 125.0
            ],
            "gyro_source": [
                "filepath": gcsvFileName,
                "lpf": isOIS ? 5.0 : 0.0,
                "imu_orientation": imuOrientation
            ],
            "offsets": [
                "0": 0.0
            ]
        ]

        if let data = try? JSONSerialization.data(withJSONObject: project, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Generates standalone per-lens `.json` Lens Profile files for Gyroflow's `camera_presets/Apple/` folder.
    static func exportLensProfilesJSON(to directory: URL) -> [URL] {
        let presets: [(CameraLens, Float)] = [
            (.ultraWide, 98.0),
            (.wide, 66.0),
            (.telephoto, 36.0),
            (.front, 72.0)
        ]
        var created: [URL] = []
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path) {
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        for (lens, defaultFOV) in presets {
            let cal = calibration(for: lens)
            let info = GyroflowClipOpticalInfo(
                lens: lens,
                captureWidth: 4032,
                captureHeight: 3024,
                outputWidth: 3072,
                outputHeight: 2304,
                fps: 24.0,
                horizontalFOVDegrees: defaultFOV,
                digitalZoomFactor: 1.0,
                intrinsicMatrix: nil
            )
            let dict = buildLensProfileDictionary(
                opticalInfo: info,
                readoutTimeMs: cal.readoutTimeMs,
                readoutDirection: cal.readoutDirection
            )
            let fileURL = directory.appendingPathComponent("Apple_OpenGateCam_iPhone11Pro_\(lens.focalLengthLabel).json")
            if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]) {
                do {
                    try data.write(to: fileURL, options: .atomic)
                    created.append(fileURL)
                } catch {}
            }
        }
        return created
    }
}
