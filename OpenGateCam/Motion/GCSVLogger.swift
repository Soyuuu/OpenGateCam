import Foundation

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
        case .topToBottom: return "0: Top → Bottom"
        case .bottomToTop: return "1: Bottom → Top"
        case .leftToRight: return "2: Left → Right (Landscape)"
        case .rightToLeft: return "3: Right → Left (Landscape)"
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
        readoutDirection: .leftToRight,
        orientation: "yXZ"
    )
}

// MARK: - GCSVLogger (GYROFLOW IMU LOG v1.3, Async Non-Blocking, Orientation-Aware)

final class GCSVLogger {
    private let writerQueue = DispatchQueue(label: "com.opengatecam.gcsv.writer", qos: .utility)

    private var fileHandle: FileHandle?
    private var targetURL: URL?
    private var isLogging = false
    private var firstFramePTS: Double?
    private var pendingLines: [String] = []
    private var pendingPreFirstFrameSamples: [IMUMotionSample] = []
    private var lastFlushTimestamp: Double = 0
    private var headerWritten = false

    private var currentVideoFileName: String = ""
    private var currentLensInfo: String = "wide"
    private var currentCalibration: GCSVLensCalibration = .default
    private var liveEISWasActive: Bool = false
    private var recordingLandscapeLeft: Bool = false

    private weak var eisController: GyroEISController?

    private let prePostRollSeconds: Double = 0.200 // 200 ms

    init(eisController: GyroEISController) {
        self.eisController = eisController
    }

    static func calibration(for lens: CameraLens) -> GCSVLensCalibration {
        let key = "opengatecam.gcsv.cal.\(lens.rawValue)"
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode(GCSVLensCalibration.self, from: data) else {
            return .default
        }
        return decoded
    }

    static func saveCalibration(_ cal: GCSVLensCalibration, for lens: CameraLens) {
        let key = "opengatecam.gcsv.cal.\(lens.rawValue)"
        if let data = try? JSONEncoder().encode(cal) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    func beginSession(
        gcsvURL: URL,
        videoFileName: String,
        lens: CameraLens,
        liveEISActive: Bool,
        isLandscapeLeft: Bool
    ) {
        let cal = Self.calibration(for: lens)
        writerQueue.async { [weak self] in
            guard let self else { return }
            self.closeFileHandleLocked()

            self.targetURL = gcsvURL
            self.currentVideoFileName = videoFileName
            self.currentLensInfo = lens.rawValue
            self.currentCalibration = cal
            self.liveEISWasActive = liveEISActive
            self.recordingLandscapeLeft = isLandscapeLeft
            self.firstFramePTS = nil
            self.pendingLines.removeAll(keepingCapacity: true)
            self.pendingPreFirstFrameSamples.removeAll(keepingCapacity: true)
            self.headerWritten = false
            self.lastFlushTimestamp = 0

            FileManager.default.createFile(atPath: gcsvURL.path, contents: nil)
            self.fileHandle = try? FileHandle(forWritingTo: gcsvURL)
            self.isLogging = (self.fileHandle != nil)
        }
    }

    /// Anchors `t = 0` strictly to the exact first video frame host-clock PTS (`CMClockGetHostTimeClock()`).
    /// Starts rows at `t >= 0` (no negative pre-roll shift that offsets Gyroflow's first sample).
    func markFirstVideoFrame(ptsSeconds: Double) {
        let recentSamples = eisController?.samples(
            from: ptsSeconds - 0.020,
            to: ptsSeconds + 0.050
        ) ?? []

        writerQueue.async { [weak self] in
            guard let self, self.isLogging, self.firstFramePTS == nil else { return }
            self.firstFramePTS = ptsSeconds
            self.writeHeaderLocked()

            var merged = recentSamples + self.pendingPreFirstFrameSamples
            self.pendingPreFirstFrameSamples.removeAll()
            merged.sort { $0.timestamp < $1.timestamp }

            // Seed exact t = 0 sample from the closest IMU reading at frame #0
            if let nearest = merged.min(by: { abs($0.timestamp - ptsSeconds) < abs($1.timestamp - ptsSeconds) }) {
                self.pendingLines.append(Self.formatRow(tMicros: 0, sample: nearest))
            }

            var lastT: Int64 = 0
            for sample in merged where sample.timestamp > ptsSeconds {
                let tMicros = Int64(((sample.timestamp - ptsSeconds) * 1_000_000.0).rounded())
                guard tMicros > lastT else { continue }
                lastT = tMicros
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
            guard tMicros > 0 else { return }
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
            self.closeFileHandleLocked()
            self.pendingLines.removeAll()
            self.pendingPreFirstFrameSamples.removeAll()

            if !wroteHeader, let url = urlToClean {
                try? FileManager.default.removeItem(at: url)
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

        let noteText = liveEISWasActive
            ? "iPhone 11 Pro Open Gate [LIVE_EIS_ACTIVE]"
            : "iPhone 11 Pro Open Gate"
        let unixTimestamp = Int64(Date().timeIntervalSince1970)
        let readoutStr = String(format: "%.2f", currentCalibration.readoutTimeMs)

        // Auto-flip X/Y orientation between Landscape Right (yXZ) and Landscape Left (YxZ)
        let resolvedOrientation: String
        if recordingLandscapeLeft {
            switch currentCalibration.orientation {
            case "yXZ": resolvedOrientation = "YxZ"
            case "YxZ": resolvedOrientation = "yXZ"
            case "YXz": resolvedOrientation = "yxZ"
            case "yxZ": resolvedOrientation = "YXz"
            default: resolvedOrientation = currentCalibration.orientation
            }
        } else {
            resolvedOrientation = currentCalibration.orientation
        }

        let resolvedDirection: Int
        if recordingLandscapeLeft {
            switch currentCalibration.readoutDirection {
            case .leftToRight: resolvedDirection = ReadoutDirection.rightToLeft.rawValue
            case .rightToLeft: resolvedDirection = ReadoutDirection.leftToRight.rawValue
            default: resolvedDirection = currentCalibration.readoutDirection.rawValue
            }
        } else {
            resolvedDirection = currentCalibration.readoutDirection.rawValue
        }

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
        frame_readout_direction,\(resolvedDirection)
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

    private static func formatRow(tMicros: Int64, sample: IMUMotionSample) -> String {
        let gx = Int((sample.rotationRate.x * 100_000.0).rounded())
        let gy = Int((sample.rotationRate.y * 100_000.0).rounded())
        let gz = Int((sample.rotationRate.z * 100_000.0).rounded())
        let ax = Int((sample.totalAcceleration.x * 100_000.0).rounded())
        let ay = Int((sample.totalAcceleration.y * 100_000.0).rounded())
        let az = Int((sample.totalAcceleration.z * 100_000.0).rounded())
        return "\(tMicros),\(gx),\(gy),\(gz),\(ax),\(ay),\(az)"
    }
}
