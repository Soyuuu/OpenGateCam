import AVFoundation
import AVKit
import CoreImage
import Photos
import SwiftUI

// MARK: - Resolved Embedded LUT Metadata for Non-Destructive In-App Media Playback

private struct ResolvedClipLUTPreview: Sendable {
    let badgeTitle: String
    let detailLabel: String
    let cubeDimension: Int
    let cubeData: Data
    let exportCubeURL: URL?
}

// MARK: - In-App Blackmagic Media Browser (Unified Custom Folder + Apple Photos Sync + Meta-LUT Player)

struct MediaBrowserView: View {
    @ObservedObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var selectedClip: RecordedClipItem?
    @State private var player: AVPlayer?
    @State private var activeAsset: AVAsset?
    @State private var resolvedVideoShareURL: URL?
    @State private var resolvedLUT: ResolvedClipLUTPreview?
    @State private var applyLUTInPlayer: Bool = true
    @State private var isLoadingClip: Bool = false
    @State private var inspectTask: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            HStack(spacing: 0) {
                // Clip List (Left Column)
                List(selection: $selectedClip) {
                    if appState.recordedClips.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Belum ada klip")
                                .font(.headline)
                                .foregroundColor(.secondary)
                            Text("Folder aktif: \(appState.activeStorageFolderName)")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        .padding(.vertical, 20)
                    } else {
                        ForEach(appState.recordedClips) { item in
                            Button {
                                selectClip(item)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 4) {
                                            Text(item.displayFileName)
                                                .font(.system(size: 12, weight: .bold, design: .monospaced))
                                                .foregroundColor(.white)
                                                .lineLimit(1)
                                            if item.isPhotosSynced {
                                                badge("PHOTOS", fg: .white, bg: .blue)
                                            }
                                            if item.hasGyroflow {
                                                badge(".GYRO", fg: .black, bg: .green)
                                            } else if item.hasGCSV {
                                                badge(".GCSV", fg: .black, bg: .cyan)
                                            }
                                            if item.hasCube {
                                                badge("LUT", fg: .black, bg: .yellow)
                                            }
                                        }
                                        Text("\(item.formattedSize) • \(item.createdAt.formatted(date: .abbreviated, time: .shortened))")
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    if selectedClip?.id == item.id {
                                        Image(systemName: "play.fill")
                                            .foregroundColor(.blue)
                                    }
                                }
                            }
                            .listRowBackground(
                                selectedClip?.id == item.id
                                    ? Color.blue.opacity(0.22)
                                    : Color.clear
                            )
                        }
                    }
                }
                .frame(width: 280)

                Divider()

                // Video Player & Actions (Right Area)
                VStack(spacing: 10) {
                    if let clip = selectedClip {
                        ZStack(alignment: .topLeading) {
                            if let activePlayer = player {
                                VideoPlayer(player: activePlayer)
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            } else {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(Color.white.opacity(0.05))
                                    .overlay(ProgressView("Memuat klip..."))
                            }

                            // Live Non-Destructive Preview Pill (REC.709 / LUT vs RAW LOG)
                            if let lutInfo = resolvedLUT {
                                HStack(spacing: 6) {
                                    Text(applyLUTInPlayer ? lutInfo.badgeTitle : "RAW LOG (ORIGINAL)")
                                        .font(.system(size: 10, weight: .heavy, design: .monospaced))
                                        .foregroundColor(applyLUTInPlayer ? .black : .white)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(applyLUTInPlayer ? Color.yellow : Color.black.opacity(0.75))
                                        .clipShape(Capsule())
                                }
                                .padding(10)
                                .allowsHitTesting(false)
                            }
                        }

                        // Action Controls Bar
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                if let lutInfo = resolvedLUT {
                                    Button {
                                        applyLUTInPlayer.toggle()
                                        Task { await rebuildPlayerComposition() }
                                    } label: {
                                        Label(
                                            applyLUTInPlayer ? "GDA / LUT ON" : "RAW LOG",
                                            systemImage: applyLUTInPlayer ? "wand.and.stars" : "eye.slash"
                                        )
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(applyLUTInPlayer ? .orange : .gray)
                                    .controlSize(.small)

                                    if let cubeURL = lutInfo.exportCubeURL {
                                        ShareLink(item: cubeURL) {
                                            Label(".cube", systemImage: "cube.transparent")
                                        }
                                        .buttonStyle(.bordered)
                                        .tint(.yellow)
                                        .controlSize(.small)
                                    }
                                }

                                if let shareVideoURL = clip.videoURL ?? resolvedVideoShareURL {
                                    ShareLink(item: shareVideoURL) {
                                        Label("Video", systemImage: "square.and.arrow.up")
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                }

                                if let gfURL = clip.gyroflowURL {
                                    ShareLink(item: gfURL) {
                                        Label(".gyroflow", systemImage: "sparkles")
                                    }
                                    .buttonStyle(.bordered)
                                    .tint(.green)
                                    .controlSize(.small)
                                }

                                if let gcsv = clip.gcsvURL {
                                    ShareLink(item: gcsv) {
                                        Label(".gcsv", systemImage: "gyroscope")
                                    }
                                    .buttonStyle(.bordered)
                                    .tint(.cyan)
                                    .controlSize(.small)
                                }

                                if !clip.isPhotosSynced, clip.videoURL != nil {
                                    Button {
                                        appState.syncClipToPhotos(clip, removeLocalDuplicate: appState.syncPhotosNoDuplicate)
                                    } label: {
                                        Label(
                                            appState.syncPhotosNoDuplicate ? "Move → Photos" : "Copy → Photos",
                                            systemImage: "photo.on.rectangle"
                                        )
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }

                                Button(role: .destructive) {
                                    inspectTask?.cancel()
                                    player?.pause()
                                    player = nil
                                    activeAsset = nil
                                    resolvedVideoShareURL = nil
                                    resolvedLUT = nil
                                    selectedClip = nil
                                    appState.deleteRecordedClip(clip)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }

                        // Info Footer (Non-Destructive Meta-LUT + Gyroflow + Photos Sync hint)
                        HStack(spacing: 8) {
                            if isLoadingClip {
                                ProgressView().scaleEffect(0.7)
                                Text("Memuat video & Meta-LUT...")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            } else if let lutInfo = resolvedLUT {
                                Text("\(lutInfo.detailLabel) • File asli tetap Log murni untuk DaVinci Resolve.")
                                    .font(.caption2)
                                    .foregroundColor(.yellow.opacity(0.9))
                                    .lineLimit(1)
                            } else if clip.hasGyroflow {
                                Text("Tip Gyroflow: buka file .gyroflow bersama .mov & .gcsv → profil lensa otomatis dimuat!")
                                    .font(.caption2)
                                    .foregroundColor(.green.opacity(0.9))
                                    .lineLimit(1)
                            } else if clip.isPhotosOnly {
                                Text("Tersinkron di Apple Photos (Album OpenGateCam) tanpa duplikat lokal.")
                                    .font(.caption2)
                                    .foregroundColor(.cyan.opacity(0.85))
                                    .lineLimit(1)
                            }
                            Spacer()
                        }
                    } else {
                        Spacer()
                        Image(systemName: "film.stack")
                            .font(.system(size: 38))
                            .foregroundColor(.secondary)
                        Text("Pilih klip untuk memutar atau membagikan file")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                        Spacer()
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
            }
            .navigationTitle("Media • \(appState.activeStorageFolderName)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        inspectTask?.cancel()
                        player?.pause()
                        dismiss()
                    }
                }
            }
            .onAppear {
                appState.requestPhotosReadAndRefreshMedia()
                if selectedClip == nil, let first = appState.recordedClips.first {
                    selectClip(first)
                }
            }
            .onDisappear {
                inspectTask?.cancel()
                player?.pause()
            }
        }
    }

    private func badge(_ text: String, fg: Color, bg: Color) -> some View {
        Text(text)
            .font(.system(size: 8, weight: .heavy, design: .monospaced))
            .foregroundColor(fg)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(bg)
            .clipShape(RoundedRectangle(cornerRadius: 3))
    }

    // MARK: - Selection & Unified Local/Photos AVAsset Loader + Meta-LUT Inspection

    private func selectClip(_ item: RecordedClipItem) {
        inspectTask?.cancel()
        selectedClip = item
        resolvedLUT = nil
        resolvedVideoShareURL = item.videoURL
        applyLUTInPlayer = true
        isLoadingClip = true
        player?.pause()
        player = nil
        activeAsset = nil

        inspectTask = Task {
            let loadedAsset: AVAsset?
            if let localURL = item.videoURL {
                loadedAsset = AVURLAsset(url: localURL)
            } else if let photoID = item.photoAssetID {
                loadedAsset = await Self.loadPhotosAVAsset(localIdentifier: photoID)
            } else {
                loadedAsset = nil
            }

            guard !Task.isCancelled, let asset = loadedAsset else {
                await MainActor.run { self.isLoadingClip = false }
                return
            }

            let urlFromAsset = (asset as? AVURLAsset)?.url
            await MainActor.run {
                self.activeAsset = asset
                if self.resolvedVideoShareURL == nil {
                    self.resolvedVideoShareURL = urlFromAsset
                }
                self.player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
            }

            let detected = await Self.inspectEmbeddedLUT(for: item, asset: asset)
            guard !Task.isCancelled else { return }

            await MainActor.run {
                self.resolvedLUT = detected
                self.isLoadingClip = false
            }
            if detected != nil {
                await rebuildPlayerComposition()
            } else {
                await MainActor.run {
                    self.player?.play()
                }
            }
        }
    }

    private static func loadPhotosAVAsset(localIdentifier: String) async -> AVAsset? {
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let phAsset = fetched.firstObject else { return nil }

        return await withCheckedContinuation { continuation in
            let opts = PHVideoRequestOptions()
            opts.isNetworkAccessAllowed = true
            opts.deliveryMode = .highQualityFormat
            PHImageManager.default().requestAVAsset(forVideo: phAsset, options: opts) { avAsset, _, _ in
                continuation.resume(returning: avAsset)
            }
        }
    }

    @MainActor
    private func rebuildPlayerComposition() async {
        guard let asset = activeAsset, let activePlayer = player else { return }
        let currentTime = activePlayer.currentTime()
        let wasPlaying = activePlayer.rate > 0.05 || currentTime == .zero

        let item = AVPlayerItem(asset: asset)

        if applyLUTInPlayer, let lut = resolvedLUT {
            let dimension = lut.cubeDimension
            let cubeData = lut.cubeData
            if let composition = try? await AVVideoComposition.videoComposition(
                with: asset,
                applyingCIFiltersWithHandler: { request in
                    let source = request.sourceImage
                    guard let filter = CIFilter(name: "CIColorCubeWithColorSpace") else {
                        request.finish(with: source, context: nil)
                        return
                    }
                    let colorSpace = source.colorSpace ?? CGColorSpaceCreateDeviceRGB()
                    filter.setValue(source, forKey: kCIInputImageKey)
                    filter.setValue(dimension, forKey: "inputCubeDimension")
                    filter.setValue(cubeData, forKey: "inputCubeData")
                    filter.setValue(colorSpace, forKey: "inputColorSpace")
                    request.finish(with: filter.outputImage ?? source, context: nil)
                }
            ) {
                item.videoComposition = composition
            }
        }

        activePlayer.replaceCurrentItem(with: item)
        if currentTime.isValid && currentTime.seconds > 0.05 {
            _ = await activePlayer.seek(to: currentTime, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        if wasPlaying {
            activePlayer.play()
        }
    }

    // MARK: - Background Metadata & 33^3 Cube Resolver

    private static func inspectEmbeddedLUT(
        for clip: RecordedClipItem,
        asset: AVAsset
    ) async -> ResolvedClipLUTPreview? {
        var metaPayload: EmbeddedMetaLUTPayload?
        var embeddedCubeText: String?
        var commentText: String?

        if let metadataItems = try? await asset.load(.metadata) {
            for item in metadataItems {
                let keyStr = (item.key as? String) ?? ""
                if keyStr == EmbeddedMetaLUTPayload.metadataKeyMetaLUT {
                    if let jsonStr = try? await item.load(.stringValue),
                       let data = jsonStr.data(using: .utf8),
                       let decoded = try? JSONDecoder().decode(EmbeddedMetaLUTPayload.self, from: data) {
                        metaPayload = decoded
                    }
                } else if keyStr == EmbeddedMetaLUTPayload.metadataKeyLUT33Zlib {
                    if let rawData = try? await item.load(.dataValue),
                       let decompressed = LUTParser.decompressUTF8(rawData) {
                        embeddedCubeText = decompressed
                    }
                } else if item.commonKey == .commonKeyDescription ||
                            item.identifier == .quickTimeMetadataComment ||
                            item.identifier == .iTunesMetadataUserComment {
                    if let str = try? await item.load(.stringValue), commentText == nil {
                        commentText = str
                    }
                }
            }
        }

        // Priority 1: Embedded 33x33x33 Display LUT inside `.mov` container
        if let cubeText = embeddedCubeText,
           let parsed = LUTParser.parseCubeTextToRGBAFloat32(cubeText) {
            let exportURL = resolveExportCubeURL(baseName: clip.baseName, existingCubeURL: clip.cubeURL, cubeText: cubeText)
            let label = metaPayload?.activeLUTTitle ?? "\(metaPayload?.colorProfileLabel ?? "Log") → Rec.709 (Embedded 33³)"
            return ResolvedClipLUTPreview(
                badgeTitle: "EMBEDDED LUT 33³",
                detailLabel: "Display LUT x33: \(label)",
                cubeDimension: parsed.dimension,
                cubeData: parsed.data,
                exportCubeURL: exportURL
            )
        }

        // Priority 2: Companion sidecar `.cube` next to `.mov`/`.mp4`
        if let sidecarCube = clip.cubeURL,
           let parsed = LUTParser.parseCubeURLToRGBAFloat32(sidecarCube) {
            let label = metaPayload?.activeLUTTitle ?? sidecarCube.deletingPathExtension().lastPathComponent
            return ResolvedClipLUTPreview(
                badgeTitle: "DISPLAY LUT 33³",
                detailLabel: "Sidecar LUT: \(label)",
                cubeDimension: parsed.dimension,
                cubeData: parsed.data,
                exportCubeURL: sidecarCube
            )
        }

        // Priority 3: Embedded Editable Meta-LUT JSON -> reconstruct exact LUT or inverse Gamma Assist Rec.709
        if let meta = metaPayload {
            if let lutFileName = meta.activeLUTFileName {
                let candidate = LUTParser.lutsDirectoryURL.appendingPathComponent(lutFileName)
                if let parsed = LUTParser.parseCubeURLToRGBAFloat32(candidate) {
                    let cube33Text = LUTParser.normalizeCubeFileTo33Text(
                        url: candidate,
                        title: meta.activeLUTTitle ?? clip.baseName
                    )
                    let exportURL = cube33Text.flatMap {
                        resolveExportCubeURL(baseName: clip.baseName, existingCubeURL: clip.cubeURL, cubeText: $0)
                    }
                    return ResolvedClipLUTPreview(
                        badgeTitle: "META-LUT: \(meta.activeLUTTitle ?? "LUT")",
                        detailLabel: "Editable Meta-LUT (\(meta.colorProfileLabel) + \(meta.activeLUTTitle ?? lutFileName))",
                        cubeDimension: parsed.dimension,
                        cubeData: parsed.data,
                        exportCubeURL: exportURL
                    )
                }
            }

            let profile = ColorProfileOption(rawValue: meta.colorProfile) ?? .appleLogGen1
            if profile.usesSoftwareLog {
                let cubeData = LogProfiles.generateGammaAssistCube33RGBAFloat32(
                    profile: profile,
                    constants: meta.logConstants
                )
                let cubeText = LogProfiles.generateGammaAssistCube33Text(
                    profile: profile,
                    constants: meta.logConstants,
                    title: "\(clip.baseName)_\(profile.shortLabel)_to_Rec709"
                )
                let exportURL = resolveExportCubeURL(baseName: clip.baseName, existingCubeURL: clip.cubeURL, cubeText: cubeText)
                return ResolvedClipLUTPreview(
                    badgeTitle: "META-LUT REC.709",
                    detailLabel: "Editable Meta-LUT: \(meta.colorProfileLabel) → Rec.709 (WB \(Int(meta.wbKelvin))K)",
                    cubeDimension: 33,
                    cubeData: cubeData,
                    exportCubeURL: exportURL
                )
            }
        }

        // Priority 4: Fallback for `.mp4` / earlier OpenGateCam Log clips (detected via Comment metadata)
        if let comment = commentText, !comment.contains("LUT: Burn-In") {
            let detectedProfile: ColorProfileOption?
            if comment.contains("Apple Log 2") {
                detectedProfile = .appleLog2Slot
            } else if comment.contains("Apple Log") {
                detectedProfile = .appleLogGen1
            } else {
                detectedProfile = nil
            }

            if let profile = detectedProfile {
                let constants = LogProfiles.activeConstants(for: profile)
                let cubeData = LogProfiles.generateGammaAssistCube33RGBAFloat32(profile: profile, constants: constants)
                let cubeText = LogProfiles.generateGammaAssistCube33Text(
                    profile: profile,
                    constants: constants,
                    title: "\(clip.baseName)_\(profile.shortLabel)_to_Rec709"
                )
                let exportURL = resolveExportCubeURL(baseName: clip.baseName, existingCubeURL: clip.cubeURL, cubeText: cubeText)
                return ResolvedClipLUTPreview(
                    badgeTitle: "GDA 709 PREVIEW",
                    detailLabel: "Auto-detected \(profile.shortLabel) → Rec.709",
                    cubeDimension: 33,
                    cubeData: cubeData,
                    exportCubeURL: exportURL
                )
            }
        }

        return nil
    }

    private static func resolveExportCubeURL(
        baseName: String,
        existingCubeURL: URL?,
        cubeText: String
    ) -> URL? {
        if let existing = existingCubeURL, FileManager.default.fileExists(atPath: existing.path) {
            return existing
        }
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(baseName)_DisplayLUT33.cube")
        do {
            try cubeText.write(to: tempURL, atomically: true, encoding: .utf8)
            return tempURL
        } catch {
            return nil
        }
    }
}
