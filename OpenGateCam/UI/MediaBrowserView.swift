import AVKit
import SwiftUI

// MARK: - In-App Blackmagic Media Browser (Documents/Clips/ + Sidecar .gcsv Badges)

struct MediaBrowserView: View {
    @ObservedObject var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var selectedClip: RecordedClipItem?
    @State private var player: AVPlayer?

    var body: some View {
        NavigationStack {
            HStack(spacing: 0) {
                // Clip List (Left Column)
                List(selection: $selectedClip) {
                    if appState.recordedClips.isEmpty {
                        Text("Belum ada klip di Documents/Clips/")
                            .foregroundColor(.secondary)
                            .padding(.vertical, 20)
                    } else {
                        ForEach(appState.recordedClips) { item in
                            Button {
                                selectClip(item)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 6) {
                                            Text(item.videoURL.lastPathComponent)
                                                .font(.system(size: 13, weight: .bold, design: .monospaced))
                                                .foregroundColor(.white)
                                            if item.hasGCSV {
                                                Text(".GCSV")
                                                    .font(.system(size: 9, weight: .heavy, design: .monospaced))
                                                    .foregroundColor(.black)
                                                    .padding(.horizontal, 4)
                                                    .padding(.vertical, 1)
                                                    .background(Color.cyan)
                                                    .clipShape(RoundedRectangle(cornerRadius: 3))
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
                .frame(width: 270)

                Divider()

                // Video Player & Actions (Right Area)
                VStack(spacing: 12) {
                    if let clip = selectedClip, let activePlayer = player {
                        VideoPlayer(player: activePlayer)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                        HStack(spacing: 12) {
                            ShareLink(item: clip.videoURL) {
                                Label("Share Video", systemImage: "square.and.arrow.up")
                            }
                            .buttonStyle(.borderedProminent)

                            if let gcsv = clip.gcsvURL {
                                ShareLink(item: gcsv) {
                                    Label("Share .gcsv", systemImage: "gyroscope")
                                }
                                .buttonStyle(.bordered)
                                .tint(.cyan)
                            }

                            Button {
                                appState.exportClipToPhotos(clip)
                            } label: {
                                Label("Photos", systemImage: "photo.on.rectangle")
                            }
                            .buttonStyle(.bordered)

                            Spacer()

                            Button(role: .destructive) {
                                activePlayer.pause()
                                player = nil
                                selectedClip = nil
                                appState.deleteRecordedClip(clip)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                            .buttonStyle(.bordered)
                        }

                        if clip.hasGCSV {
                            Text("Tip Gyroflow: transfer video + .gcsv lewat Files app / AirDrop / Kabel (ekspor ke Photos membuang .gcsv).")
                                .font(.caption2)
                                .foregroundColor(.secondary)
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
            .navigationTitle("Media (Documents/Clips)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        player?.pause()
                        dismiss()
                    }
                }
            }
            .onAppear {
                appState.refreshMediaLibrary()
                if selectedClip == nil, let first = appState.recordedClips.first {
                    selectClip(first)
                }
            }
            .onDisappear {
                player?.pause()
            }
        }
    }

    private func selectClip(_ item: RecordedClipItem) {
        selectedClip = item
        player?.pause()
        let newPlayer = AVPlayer(url: item.videoURL)
        player = newPlayer
        newPlayer.play()
    }
}
