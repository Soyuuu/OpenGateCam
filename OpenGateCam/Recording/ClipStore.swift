import AVFoundation
import Foundation
import Photos

// MARK: - Container Format

enum VideoContainerOption: String, CaseIterable, Identifiable, Sendable {
    case mov
    case mp4

    var id: String { rawValue }

    var fileExtension: String { rawValue }

    var label: String {
        rawValue.uppercased()
    }

    var avFileType: AVFileType {
        switch self {
        case .mov: return .mov
        case .mp4: return .mp4
        }
    }
}

// MARK: - Clip Descriptor & Recorded Library Item

struct ClipDescriptor: Sendable {
    let index: Int
    let baseName: String
    let videoURL: URL
    let sidecarGCSVURL: URL
    let sidecarCubeURL: URL

    var fileName: String {
        videoURL.lastPathComponent
    }
}

struct RecordedClipItem: Identifiable, Hashable, Sendable {
    let id: String
    let baseName: String
    let videoURL: URL
    let gcsvURL: URL?
    let cubeURL: URL?
    let fileSizeBytes: Int64
    let createdAt: Date

    var hasGCSV: Bool { gcsvURL != nil }
    var hasCube: Bool { cubeURL != nil }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: fileSizeBytes, countStyle: .file)
    }
}

struct StorageSummary: Equatable, Sendable {
    let remainingDuration: TimeInterval
    let usedFraction: Double
    let usedPercentInt: Int
    let freeGBText: String

    static let placeholder = StorageSummary(
        remainingDuration: 0,
        usedFraction: 0.5,
        usedPercentInt: 0,
        freeGBText: "--"
    )
}

// MARK: - ClipStore Error

enum ClipStoreError: LocalizedError {
    case photosPermissionDenied

    var errorDescription: String? {
        switch self {
        case .photosPermissionDenied:
            return "Izin Photos ditolak. Klip tetap tersimpan aman di Files app → OpenGateCam/Clips."
        }
    }
}

// MARK: - ClipStore (Documents/Clips/CLIP_XXXX + Sidecar Pairing + Media Management)

final class ClipStore {
    let clipsDirectoryURL: URL

    private let lock = NSLock()
    private var nextClipIndex: Int = 1

    init() {
        let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        self.clipsDirectoryURL = documentsURL.appendingPathComponent("Clips", isDirectory: true)
        ensureClipsDirectoryExists()
        self.nextClipIndex = scanNextAvailableIndex()
    }

    private func ensureClipsDirectoryExists() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: clipsDirectoryURL.path) {
            try? fm.createDirectory(at: clipsDirectoryURL, withIntermediateDirectories: true)
        }
    }

    private func scanNextAvailableIndex() -> Int {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: clipsDirectoryURL.path) else {
            return 1
        }

        var highest = 0
        for name in entries {
            let base = (name as NSString).deletingPathExtension
            guard base.hasPrefix("CLIP_") else { continue }
            let suffix = base.dropFirst(5)
            if let number = Int(suffix), number > highest {
                highest = number
            }
        }
        return highest + 1
    }

    func peekNextClipBaseName() -> String {
        lock.lock()
        let idx = nextClipIndex
        lock.unlock()
        return Self.formatClipBaseName(idx)
    }

    func allocateNextClip(container: VideoContainerOption) -> ClipDescriptor {
        lock.lock()
        defer { lock.unlock() }

        ensureClipsDirectoryExists()

        var candidate = nextClipIndex
        while true {
            let base = Self.formatClipBaseName(candidate)
            let videoURL = clipsDirectoryURL.appendingPathComponent("\(base).\(container.fileExtension)")
            let gcsvURL = clipsDirectoryURL.appendingPathComponent("\(base).gcsv")
            let cubeURL = clipsDirectoryURL.appendingPathComponent("\(base).cube")
            if !FileManager.default.fileExists(atPath: videoURL.path) &&
               !FileManager.default.fileExists(atPath: gcsvURL.path) {
                nextClipIndex = candidate + 1
                return ClipDescriptor(
                    index: candidate,
                    baseName: base,
                    videoURL: videoURL,
                    sidecarGCSVURL: gcsvURL,
                    sidecarCubeURL: cubeURL
                )
            }
            candidate += 1
        }
    }

    func removeEmptyClipIfNeeded(at url: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? NSNumber,
           size.int64Value == 0 {
            try? fm.removeItem(at: url)
        }
    }

    // MARK: - Media Library Browser Helpers

    func listRecordedClips() -> [RecordedClipItem] {
        ensureClipsDirectoryExists()
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: clipsDirectoryURL,
            includingPropertiesForKeys: [.fileSizeKey, .creationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let videoExts: Set<String> = ["mov", "mp4"]
        var items: [RecordedClipItem] = []

        for url in urls where videoExts.contains(url.pathExtension.lowercased()) {
            let base = url.deletingPathExtension().lastPathComponent
            let candidateGCSV = clipsDirectoryURL.appendingPathComponent("\(base).gcsv")
            let gcsvURL = fm.fileExists(atPath: candidateGCSV.path) ? candidateGCSV : nil
            let candidateCube = clipsDirectoryURL.appendingPathComponent("\(base).cube")
            let cubeURL = fm.fileExists(atPath: candidateCube.path) ? candidateCube : nil

            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .creationDateKey])
            let size = Int64(values?.fileSize ?? 0)
            let date = values?.creationDate ?? Date.distantPast

            items.append(
                RecordedClipItem(
                    id: url.lastPathComponent,
                    baseName: base,
                    videoURL: url,
                    gcsvURL: gcsvURL,
                    cubeURL: cubeURL,
                    fileSizeBytes: size,
                    createdAt: date
                )
            )
        }

        return items.sorted { $0.createdAt > $1.createdAt }
    }

    func deleteClip(_ item: RecordedClipItem) {
        try? FileManager.default.removeItem(at: item.videoURL)
        if let gcsv = item.gcsvURL {
            try? FileManager.default.removeItem(at: gcsv)
        }
        if let cube = item.cubeURL {
            try? FileManager.default.removeItem(at: cube)
        }
    }

    // MARK: - Storage Summary (for Blackmagic Internal Storage Card)

    func storageSummary(bitrateMbps: Double) -> StorageSummary {
        let keys: Set<URLResourceKey> = [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeTotalCapacityKey
        ]
        guard let values = try? clipsDirectoryURL.resourceValues(forKeys: keys),
              let available = values.volumeAvailableCapacityForImportantUsage else {
            return .placeholder
        }

        let total = Int64(values.volumeTotalCapacity ?? 0)
        let usedFraction: Double
        if total > 0 {
            usedFraction = min(max(Double(total - available) / Double(total), 0.0), 1.0)
        } else {
            usedFraction = 0.0
        }

        let safetyReserve: Int64 = 250 * 1024 * 1024
        let usableBytes = max(0, available - safetyReserve)
        let bytesPerSecond = max(1.0, (bitrateMbps * 1_000_000.0) / 8.0)
        let remainingSeconds = Double(usableBytes) / bytesPerSecond

        let freeGB = Double(available) / 1_000_000_000.0
        let freeGBText = freeGB >= 10 ? "\(Int(freeGB.rounded()))GB" : String(format: "%.1fGB", freeGB)

        return StorageSummary(
            remainingDuration: remainingSeconds,
            usedFraction: usedFraction,
            usedPercentInt: Int((usedFraction * 100.0).rounded()),
            freeGBText: freeGBText
        )
    }

    // MARK: - Photos Export

    func exportToPhotos(videoURL: URL) async -> Result<Void, Error> {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            return .failure(ClipStoreError.photosPermissionDenied)
        }

        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: videoURL)
            }
            return .success(())
        } catch {
            return .failure(error)
        }
    }

    private static func formatClipBaseName(_ index: Int) -> String {
        String(format: "CLIP_%04d", index)
    }
}
