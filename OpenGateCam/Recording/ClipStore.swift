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

// MARK: - Clip Descriptor & Unified Recorded Library Item

struct ClipDescriptor: Sendable {
    let index: Int
    let baseName: String
    let videoURL: URL
    let sidecarGCSVURL: URL
    let sidecarGyroflowURL: URL
    let sidecarCubeURL: URL

    var fileName: String {
        videoURL.lastPathComponent
    }
}

struct RecordedClipItem: Identifiable, Hashable, Sendable {
    let id: String
    let baseName: String
    let displayFileName: String
    /// Non-nil when video exists locally in Default/Custom folder; nil when synced exclusively to Apple Photos (no duplicate).
    let videoURL: URL?
    /// Non-nil when clip is stored/synced in Apple Photos (`PHAsset.localIdentifier`).
    let photoAssetID: String?
    let gcsvURL: URL?
    let gyroflowURL: URL?
    let cubeURL: URL?
    let fileSizeBytes: Int64
    let createdAt: Date

    var isPhotosSynced: Bool { photoAssetID != nil }
    var isPhotosOnly: Bool { photoAssetID != nil && videoURL == nil }
    var hasGCSV: Bool { gcsvURL != nil }
    var hasGyroflow: Bool { gyroflowURL != nil }
    var hasCube: Bool { cubeURL != nil }

    var formattedSize: String {
        if fileSizeBytes <= 0 { return isPhotosOnly ? "Photos" : "--" }
        return ByteCountFormatter.string(fromByteCount: fileSizeBytes, countStyle: .file)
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

// MARK: - Persisted Photos Sync Link (Pairs PHAsset <-> Sidecar .gcsv / .gyroflow / .cube Without Duplicating Video!)

private struct PhotosSyncRecord: Codable {
    var baseName: String
    var fileName: String
    var photoAssetID: String
    var fileSizeBytes: Int64
    var createdAt: Date
}

// MARK: - ClipStore Error

enum ClipStoreError: LocalizedError {
    case photosPermissionDenied
    case photosCreationFailed
    case folderAccessDenied
    case folderNotWritable

    var errorDescription: String? {
        switch self {
        case .photosPermissionDenied:
            return "Izin Photos ditolak. Klip tetap tersimpan aman di folder penyimpanan."
        case .photosCreationFailed:
            return "Gagal menyimpan video ke Apple Photos."
        case .folderAccessDenied:
            return "Tidak dapat mengakses folder custom tersebut."
        case .folderNotWritable:
            return "Folder yang dipilih tidak bisa ditulisi (read-only)."
        }
    }
}

// MARK: - ClipStore (Custom Save Folder + Apple Photos Zero-Duplicate Sync + Sidecar Pairing)

final class ClipStore {
    static let photosAlbumName = "OpenGateCam"

    private static let customFolderBookmarkKey = "opengatecam.clipStore.customFolderBookmark"
    private static let customFolderNameKey = "opengatecam.clipStore.customFolderName"

    private let defaultDirectoryURL: URL
    private let syncIndexURL: URL
    private var activeDirectoryURL: URL
    private var securityScopedURL: URL?

    private let lock = NSLock()
    private var nextClipIndex: Int = 1
    private var photosSyncIndex: [String: PhotosSyncRecord] = [:] // key: baseName

    var clipsDirectoryURL: URL {
        lock.lock()
        defer { lock.unlock() }
        return activeDirectoryURL
    }

    var isUsingCustomFolder: Bool {
        lock.lock()
        defer { lock.unlock() }
        return securityScopedURL != nil
    }

    var activeFolderDisplayName: String {
        lock.lock()
        let isCustom = (securityScopedURL != nil)
        let folderName = activeDirectoryURL.lastPathComponent
        lock.unlock()
        if isCustom {
            return folderName.isEmpty ? "Folder Custom" : folderName
        }
        return "OpenGateCam/Clips (Default)"
    }

    init() {
        let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        self.defaultDirectoryURL = documentsURL.appendingPathComponent("Clips", isDirectory: true)
        self.syncIndexURL = documentsURL.appendingPathComponent(".photos_sync_index.json")
        self.activeDirectoryURL = defaultDirectoryURL

        ensureDirectoryExists(defaultDirectoryURL)
        loadPhotosSyncIndex()
        restoreCustomFolderBookmarkIfAvailable()
        self.nextClipIndex = scanNextAvailableIndex()
    }

    deinit {
        securityScopedURL?.stopAccessingSecurityScopedResource()
    }

    // MARK: - Custom Save Folder (iOS Security-Scoped Bookmark)

    private func restoreCustomFolderBookmarkIfAvailable() {
        guard let bookmarkData = UserDefaults.standard.data(forKey: Self.customFolderBookmarkKey) else {
            return
        }
        var isStale = false
        guard let resolved = try? URL(
            resolvingBookmarkData: bookmarkData,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            return
        }

        guard resolved.startAccessingSecurityScopedResource() else {
            return
        }

        if Self.verifyWritable(directory: resolved) {
            securityScopedURL = resolved
            activeDirectoryURL = resolved
            if isStale, let fresh = try? resolved.bookmarkData(
                options: .minimalBookmark,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            ) {
                UserDefaults.standard.set(fresh, forKey: Self.customFolderBookmarkKey)
            }
        } else {
            resolved.stopAccessingSecurityScopedResource()
        }
    }

    func setCustomFolder(url: URL) -> Result<String, Error> {
        let started = url.startAccessingSecurityScopedResource()
        guard started || FileManager.default.isWritableFile(atPath: url.path) else {
            return .failure(ClipStoreError.folderAccessDenied)
        }

        guard Self.verifyWritable(directory: url) else {
            if started { url.stopAccessingSecurityScopedResource() }
            return .failure(ClipStoreError.folderNotWritable)
        }

        let bookmark = try? url.bookmarkData(
            options: .minimalBookmark,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )

        lock.lock()
        if let old = securityScopedURL, old != url {
            old.stopAccessingSecurityScopedResource()
        }
        securityScopedURL = started ? url : nil
        activeDirectoryURL = url
        nextClipIndex = scanNextAvailableIndexLocked()
        lock.unlock()

        if let bookmark {
            UserDefaults.standard.set(bookmark, forKey: Self.customFolderBookmarkKey)
        }
        UserDefaults.standard.set(url.lastPathComponent, forKey: Self.customFolderNameKey)
        return .success(url.lastPathComponent)
    }

    func resetToDefaultFolder() {
        lock.lock()
        securityScopedURL?.stopAccessingSecurityScopedResource()
        securityScopedURL = nil
        activeDirectoryURL = defaultDirectoryURL
        ensureDirectoryExists(defaultDirectoryURL)
        nextClipIndex = scanNextAvailableIndexLocked()
        lock.unlock()

        UserDefaults.standard.removeObject(forKey: Self.customFolderBookmarkKey)
        UserDefaults.standard.removeObject(forKey: Self.customFolderNameKey)
    }

    private static func verifyWritable(directory: URL) -> Bool {
        let probe = directory.appendingPathComponent(".ogc_probe_\(UUID().uuidString)")
        do {
            try Data([0x4F]).write(to: probe)
            try? FileManager.default.removeItem(at: probe)
            return true
        } catch {
            return false
        }
    }

    private func ensureDirectoryExists(_ url: URL) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try? fm.createDirectory(at: url, withIntermediateDirectories: true)
        }
    }

    private func scanNextAvailableIndex() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return scanNextAvailableIndexLocked()
    }

    private func scanNextAvailableIndexLocked() -> Int {
        var highest = 0
        let fm = FileManager.default
        if let entries = try? fm.contentsOfDirectory(atPath: activeDirectoryURL.path) {
            for name in entries {
                let base = (name as NSString).deletingPathExtension
                guard base.hasPrefix("CLIP_") else { continue }
                let suffix = base.dropFirst(5).prefix(while: \.isNumber)
                if let number = Int(suffix), number > highest {
                    highest = number
                }
            }
        }
        for key in photosSyncIndex.keys where key.hasPrefix("CLIP_") {
            let suffix = key.dropFirst(5).prefix(while: \.isNumber)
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

        let dir = activeDirectoryURL
        ensureDirectoryExists(dir)

        var candidate = nextClipIndex
        while true {
            let base = Self.formatClipBaseName(candidate)
            let videoURL = dir.appendingPathComponent("\(base).\(container.fileExtension)")
            let gcsvURL = dir.appendingPathComponent("\(base).gcsv")
            let gyroflowURL = dir.appendingPathComponent("\(base).gyroflow")
            let cubeURL = dir.appendingPathComponent("\(base).cube")
            if !FileManager.default.fileExists(atPath: videoURL.path) &&
               !FileManager.default.fileExists(atPath: gcsvURL.path) &&
               photosSyncIndex[base] == nil {
                nextClipIndex = candidate + 1
                return ClipDescriptor(
                    index: candidate,
                    baseName: base,
                    videoURL: videoURL,
                    sidecarGCSVURL: gcsvURL,
                    sidecarGyroflowURL: gyroflowURL,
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

    // MARK: - Unified Media Library (Local/Custom Folder + Apple Photos "OpenGateCam" Synced — ZERO Duplicates!)

    func listRecordedClips() -> [RecordedClipItem] {
        let dir = clipsDirectoryURL
        ensureDirectoryExists(dir)
        let fm = FileManager.default

        var itemsByBase: [String: RecordedClipItem] = [:]
        var seenPhotoIDs = Set<String>()

        lock.lock()
        let syncSnapshot = photosSyncIndex
        lock.unlock()

        // 1. Scan active folder (Default or Custom Folder) for local video files
        let videoExts: Set<String> = ["mov", "mp4"]
        if let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .creationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            for url in urls where videoExts.contains(url.pathExtension.lowercased()) {
                let base = url.deletingPathExtension().lastPathComponent
                let gcsv = Self.existingFile(dir.appendingPathComponent("\(base).gcsv"))
                let gf = Self.existingFile(dir.appendingPathComponent("\(base).gyroflow"))
                let cube = Self.existingFile(dir.appendingPathComponent("\(base).cube"))

                let values = try? url.resourceValues(forKeys: [.fileSizeKey, .creationDateKey])
                let size = Int64(values?.fileSize ?? 0)
                let date = values?.creationDate ?? Date.distantPast
                let linkedPhotoID = syncSnapshot[base]?.photoAssetID
                if let pid = linkedPhotoID { seenPhotoIDs.insert(pid) }

                itemsByBase[base] = RecordedClipItem(
                    id: "local:\(base)",
                    baseName: base,
                    displayFileName: url.lastPathComponent,
                    videoURL: url,
                    photoAssetID: linkedPhotoID,
                    gcsvURL: gcsv,
                    gyroflowURL: gf,
                    cubeURL: cube,
                    fileSizeBytes: size,
                    createdAt: date
                )
            }
        }

        // 2. Merge synced Apple Photos videos (if Photos read permission granted) without duplicating local clips!
        let auth = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if auth == .authorized || auth == .limited {
            // 2a. Check records in our Photos Sync index (also auto-prunes clips deleted in Apple Photos app!)
            var staleBases: [String] = []
            let indexedIDs = syncSnapshot.values.map(\.photoAssetID)
            var validAssetsByID: [String: PHAsset] = [:]
            if !indexedIDs.isEmpty {
                let fetched = PHAsset.fetchAssets(withLocalIdentifiers: indexedIDs, options: nil)
                fetched.enumerateObjects { asset, _, _ in
                    validAssetsByID[asset.localIdentifier] = asset
                }
            }

            for (base, rec) in syncSnapshot {
                if let asset = validAssetsByID[rec.photoAssetID] {
                    seenPhotoIDs.insert(asset.localIdentifier)
                    if itemsByBase[base] == nil {
                        let gcsv = Self.existingFile(dir.appendingPathComponent("\(base).gcsv"))
                        let gf = Self.existingFile(dir.appendingPathComponent("\(base).gyroflow"))
                        let cube = Self.existingFile(dir.appendingPathComponent("\(base).cube"))
                        itemsByBase[base] = RecordedClipItem(
                            id: "photo:\(asset.localIdentifier)",
                            baseName: base,
                            displayFileName: rec.fileName,
                            videoURL: nil,
                            photoAssetID: asset.localIdentifier,
                            gcsvURL: gcsv,
                            gyroflowURL: gf,
                            cubeURL: cube,
                            fileSizeBytes: rec.fileSizeBytes,
                            createdAt: asset.creationDate ?? rec.createdAt
                        )
                    }
                } else {
                    // Clip was deleted by user inside Apple Photos app -> keep app in sync & clean stale record!
                    staleBases.append(base)
                }
            }

            if !staleBases.isEmpty {
                lock.lock()
                for b in staleBases { photosSyncIndex.removeValue(forKey: b) }
                savePhotosSyncIndexLocked()
                lock.unlock()
            }

            // 2b. Also include any other videos inside the "OpenGateCam" Photos album not yet in the index
            if let album = fetchOpenGateCamAlbum() {
                let opts = PHFetchOptions()
                opts.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue)
                opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
                let albumAssets = PHAsset.fetchAssets(in: album, options: opts)
                albumAssets.enumerateObjects { asset, _, _ in
                    guard !seenPhotoIDs.contains(asset.localIdentifier) else { return }
                    seenPhotoIDs.insert(asset.localIdentifier)
                    let origName = PHAssetResource.assetResources(for: asset)
                        .first(where: { $0.type == .video })?.originalFilename ?? "OpenGateCam.mov"
                    let base = (origName as NSString).deletingPathExtension
                    if itemsByBase[base] != nil { return }
                    let gcsv = Self.existingFile(dir.appendingPathComponent("\(base).gcsv"))
                    let gf = Self.existingFile(dir.appendingPathComponent("\(base).gyroflow"))
                    let cube = Self.existingFile(dir.appendingPathComponent("\(base).cube"))
                    itemsByBase[asset.localIdentifier] = RecordedClipItem(
                        id: "photo:\(asset.localIdentifier)",
                        baseName: base,
                        displayFileName: origName,
                        videoURL: nil,
                        photoAssetID: asset.localIdentifier,
                        gcsvURL: gcsv,
                        gyroflowURL: gf,
                        cubeURL: cube,
                        fileSizeBytes: 0,
                        createdAt: asset.creationDate ?? Date.distantPast
                    )
                }
            }
        }

        return itemsByBase.values.sorted { $0.createdAt > $1.createdAt }
    }

    private static func existingFile(_ url: URL) -> URL? {
        FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Deletes local files + sidecars AND synchronously deletes the linked `PHAsset` in Apple Photos if synced!
    func deleteClip(_ item: RecordedClipItem) async {
        if let localURL = item.videoURL {
            try? FileManager.default.removeItem(at: localURL)
        }
        if let gcsv = item.gcsvURL {
            try? FileManager.default.removeItem(at: gcsv)
        }
        if let gf = item.gyroflowURL {
            try? FileManager.default.removeItem(at: gf)
        }
        if let cube = item.cubeURL {
            try? FileManager.default.removeItem(at: cube)
        }

        lock.lock()
        photosSyncIndex.removeValue(forKey: item.baseName)
        savePhotosSyncIndexLocked()
        lock.unlock()

        if let photoID = item.photoAssetID {
            let auth = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            if auth == .authorized || auth == .limited {
                try? await PHPhotoLibrary.shared().performChanges {
                    let assets = PHAsset.fetchAssets(withLocalIdentifiers: [photoID], options: nil)
                    if assets.count > 0 {
                        PHAssetChangeRequest.deleteAssets(assets)
                    }
                }
            }
        }
    }

    // MARK: - Storage Summary (for Blackmagic Internal Storage Card)

    func storageSummary(bitrateMbps: Double) -> StorageSummary {
        let dir = clipsDirectoryURL
        let keys: Set<URLResourceKey> = [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeTotalCapacityKey
        ]
        guard let values = try? dir.resourceValues(forKeys: keys),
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

    // MARK: - Apple Photos Sync (Zero Duplicate Option!)

    /// Saves a recorded video into Apple Photos' `OpenGateCam` album.
    /// When `removeLocalAfterSync == true`, deletes the duplicate local video file once confirmed in Photos
    /// while preserving `.gcsv`, `.gyroflow`, and `.cube` sidecars and linking the `PHAsset` to the in-app Media Player!
    func syncVideoToPhotos(
        videoURL: URL,
        baseName: String,
        removeLocalAfterSync: Bool
    ) async -> Result<String, Error> {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else {
            return .failure(ClipStoreError.photosPermissionDenied)
        }

        // Avoid creating a duplicate in Photos if already synced!
        lock.lock()
        let existingID = photosSyncIndex[baseName]?.photoAssetID
        lock.unlock()
        if let existingID {
            let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [existingID], options: nil)
            if fetched.count > 0 {
                if removeLocalAfterSync {
                    try? FileManager.default.removeItem(at: videoURL)
                }
                return .success(existingID)
            }
        }

        let fileSize = (try? videoURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        let fileName = videoURL.lastPathComponent
        let existingAlbum = fetchOpenGateCamAlbum()

        do {
            var createdAssetID: String?
            try await PHPhotoLibrary.shared().performChanges {
                guard let creationReq = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: videoURL),
                      let placeholder = creationReq.placeholderForCreatedAsset else {
                    return
                }
                createdAssetID = placeholder.localIdentifier
                if let album = existingAlbum {
                    PHAssetCollectionChangeRequest(for: album)?.addAssets([placeholder] as NSFastEnumeration)
                } else {
                    let albumReq = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: Self.photosAlbumName)
                    albumReq.addAssets([placeholder] as NSFastEnumeration)
                }
            }

            guard let assetID = createdAssetID else {
                return .failure(ClipStoreError.photosCreationFailed)
            }

            lock.lock()
            photosSyncIndex[baseName] = PhotosSyncRecord(
                baseName: baseName,
                fileName: fileName,
                photoAssetID: assetID,
                fileSizeBytes: fileSize,
                createdAt: Date()
            )
            savePhotosSyncIndexLocked()
            lock.unlock()

            if removeLocalAfterSync {
                try? FileManager.default.removeItem(at: videoURL)
            }
            return .success(assetID)
        } catch {
            return .failure(error)
        }
    }

    func exportToPhotos(videoURL: URL) async -> Result<Void, Error> {
        let baseName = videoURL.deletingPathExtension().lastPathComponent
        let res = await syncVideoToPhotos(videoURL: videoURL, baseName: baseName, removeLocalAfterSync: false)
        switch res {
        case .success: return .success(())
        case .failure(let err): return .failure(err)
        }
    }

    private func fetchOpenGateCamAlbum() -> PHAssetCollection? {
        let opts = PHFetchOptions()
        opts.predicate = NSPredicate(format: "title = %@", Self.photosAlbumName)
        return PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: opts).firstObject
    }

    private func loadPhotosSyncIndex() {
        guard let data = try? Data(contentsOf: syncIndexURL),
              let decoded = try? JSONDecoder().decode([String: PhotosSyncRecord].self, from: data) else {
            return
        }
        photosSyncIndex = decoded
    }

    private func savePhotosSyncIndexLocked() {
        if let data = try? JSONEncoder().encode(photosSyncIndex) {
            try? data.write(to: syncIndexURL, options: .atomic)
        }
    }

    private static func formatClipBaseName(_ index: Int) -> String {
        String(format: "CLIP_%04d", index)
    }
}
