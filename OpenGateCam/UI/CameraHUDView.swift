import SwiftUI
import UIKit

// MARK: - Phase 1 Landscape Camera HUD (Blackmagic-Inspired)

struct CameraHUDView: View {
    @ObservedObject var appState: AppState
    @State private var showSettingsSheet = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // Live Zero-Copy Metal Preview
            MetalPreviewView(
                pipeline: appState.metalPipeline,
                preferredFPS: appState.previewPreferredFPS
            )
            .ignoresSafeArea()

            if appState.permissionState == .denied {
                permissionDeniedOverlay
            } else {
                hudOverlay
            }
        }
        .sheet(isPresented: $showSettingsSheet) {
            Phase1SettingsSheet(appState: appState)
                .preferredColorScheme(.dark)
        }
    }

    // MARK: - Main HUD Layout

    private var hudOverlay: some View {
        VStack(spacing: 0) {
            topStatusBar
                .padding(.horizontal, 14)
                .padding(.top, 8)

            Spacer(minLength: 0)

            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 6) {
                    if let error = appState.errorBanner {
                        bannerPill(text: error, tint: .red)
                    }
                    if let status = appState.statusBanner {
                        bannerPill(text: status, tint: .green)
                    }
                }
                .padding(.leading, 14)

                Spacer()

                rightControlRail
                    .padding(.trailing, 14)
            }

            Spacer(minLength: 0)

            bottomInfoBar
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
        }
    }

    // MARK: - Top Bar

    private var topStatusBar: some View {
        HStack(spacing: 8) {
            // Physical Lens Switcher (0.5x / 1x / 2x)
            HStack(spacing: 4) {
                ForEach(appState.availableLenses) { lens in
                    Button {
                        appState.selectLens(lens)
                    } label: {
                        Text(lens.label)
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundColor(appState.selectedLens == lens ? .black : .white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(
                                appState.selectedLens == lens
                                    ? Color.orange
                                    : Color.white.opacity(0.14)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .disabled(appState.isRecording || appState.isConfiguringCamera)
                }
            }
            .padding(3)
            .background(Color.black.opacity(0.65))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            // Open Gate / Unlocked Mode Picker
            Menu {
                ForEach(CaptureMode.allCases) { mode in
                    Button {
                        appState.selectCaptureMode(mode)
                    } label: {
                        HStack {
                            Text(mode.displayTitle)
                            if appState.captureMode == mode {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                hudMetricPill(
                    title: "FORMAT",
                    value: appState.captureMode.shortLabel,
                    accent: appState.isOpenGateActive ? .orange : .cyan
                )
            }
            .disabled(appState.isRecording || appState.isConfiguringCamera)

            // FPS Selector
            Menu {
                ForEach(appState.supportedFPSPresets, id: \.self) { fps in
                    Button {
                        appState.selectFPS(fps)
                    } label: {
                        let label = abs(fps.rounded() - fps) < 0.05
                            ? "\(Int(fps.rounded())) fps"
                            : String(format: "%.2f fps", fps)
                        HStack {
                            Text(label)
                            if abs(appState.targetFPS - fps) < 0.1 {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                hudMetricPill(
                    title: "FPS",
                    value: formatFPS(appState.targetFPS),
                    accent: .white
                )
            }
            .disabled(appState.isRecording || appState.isConfiguringCamera)

            // Live Exposure Readout (Phase 1 Read-Only; Phase 3 Manual)
            hudMetricPill(title: "SHUTTER", value: appState.currentShutterText, accent: .white)
            hudMetricPill(
                title: "ISO",
                value: appState.currentISO > 0 ? "\(Int(appState.currentISO.rounded()))" : "--",
                accent: .white
            )

            // Stabilization Status Badge (Always Off in Open Gate 4:3)
            hudMetricPill(
                title: "ISP STAB",
                value: appState.isOpenGateActive ? "OFF (OG)" : "OFF",
                accent: .secondary
            )

            Spacer(minLength: 4)

            // Storage, Thermal & Battery Cluster
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    Circle()
                        .fill(appState.thermalLevel.color)
                        .frame(width: 8, height: 8)
                    Text(appState.thermalLevel.rawValue)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(appState.thermalLevel.color)
                }

                Divider()
                    .frame(height: 14)
                    .background(Color.white.opacity(0.25))

                Text("REC \(appState.remainingStorageText)")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white)

                Text("\(Int((appState.batteryLevel * 100).rounded()))%")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundColor(appState.batteryLevel < 0.2 ? .red : .white.opacity(0.85))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.black.opacity(0.65))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    // MARK: - Right Control Rail

    private var rightControlRail: some View {
        VStack(spacing: 14) {
            // Settings Button
            Button {
                showSettingsSheet = true
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 18, weight: .semibold))
                    Text("SETUP")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                }
                .foregroundColor(.white)
                .frame(width: 56, height: 48)
                .background(Color.black.opacity(0.65))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Color.white.opacity(0.18), lineWidth: 1)
                )
            }
            .disabled(appState.isRecording)

            // Main Record Trigger
            Button {
                appState.toggleRecording()
            } label: {
                ZStack {
                    Circle()
                        .stroke(Color.white, lineWidth: 3.5)
                        .frame(width: 68, height: 68)

                    if appState.isRecording {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.red)
                            .frame(width: 28, height: 28)
                    } else {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 54, height: 54)
                    }
                }
            }
            .disabled(!appState.isSessionRunning || appState.isConfiguringCamera)

            // Timer & Dropped Frame Counter
            VStack(spacing: 3) {
                Text(AppState.formatDuration(appState.recordingDuration))
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundColor(appState.isRecording ? .red : .white.opacity(0.75))

                Text("DROP \(appState.droppedFrameCount)")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundColor(appState.droppedFrameCount > 0 ? .red : .white.opacity(0.6))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.black.opacity(0.65))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    // MARK: - Bottom Info Bar

    private var bottomInfoBar: some View {
        HStack(spacing: 10) {
            // Active Clip Name
            HStack(spacing: 6) {
                Circle()
                    .fill(appState.isRecording ? Color.red : Color.white.opacity(0.35))
                    .frame(width: 8, height: 8)
                Text(appState.activeRecordingClipName ?? appState.nextClipFileName)
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundColor(.white)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.black.opacity(0.65))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            // Sensor -> Writer Resolution + Codec + Color Space Readout
            let src = appState.activeCaptureDimensions
            let dst = appState.activeOutputDimensions
            let resText = (src.width == dst.width && src.height == dst.height)
                ? "\(dst.width)×\(dst.height)"
                : "\(src.width)×\(src.height) → \(dst.width)×\(dst.height)"

            HStack(spacing: 8) {
                if appState.isOpenGateActive {
                    Text("4:3 OPEN GATE")
                        .font(.system(size: 10, weight: .heavy, design: .monospaced))
                        .foregroundColor(.black)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                }

                Text(resText)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white)

                Text("•")
                    .foregroundColor(.white.opacity(0.4))

                Text("\(appState.codec.label) \(Int(appState.bitrateMbps))M")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.9))

                Text("•")
                    .foregroundColor(.white.opacity(0.4))

                Text("\(appState.activeColorSpaceName) (\(appState.activePixelFormatLabel))")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundColor(.white.opacity(0.8))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.black.opacity(0.65))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            Spacer()

            // Live Measured FPS
            Text(String(format: "%.1f fps", appState.measuredFPS))
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundColor(.white.opacity(0.75))
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(Color.black.opacity(0.65))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    // MARK: - Components

    private func hudMetricPill(title: String, value: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.system(size: 8, weight: .bold, design: .monospaced))
                .foregroundColor(.white.opacity(0.55))
            Text(value)
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundColor(accent)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Color.black.opacity(0.65))
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private func bannerPill(text: String, tint: Color) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .semibold, design: .monospaced))
            .foregroundColor(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(tint.opacity(0.85))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var permissionDeniedOverlay: some View {
        VStack(spacing: 14) {
            Image(systemName: "camera.fill")
                .font(.system(size: 36))
                .foregroundColor(.orange)
            Text("Izin Kamera Diperlukan")
                .font(.headline)
                .foregroundColor(.white)
            Text("Buka Settings iOS dan aktifkan akses Kamera & Mikrofon untuk OpenGateCam.")
                .font(.subheadline)
                .foregroundColor(.white.opacity(0.75))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            Button("Buka Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
        }
        .padding(24)
        .background(Color.black.opacity(0.85))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func formatFPS(_ fps: Double) -> String {
        if abs(fps.rounded() - fps) < 0.05 {
            return "\(Int(fps.rounded()))"
        }
        return String(format: "%.2f", fps)
    }
}

// MARK: - Phase 1 Settings Sheet (Record, Open Gate Presets & All Unlocked Browser)

private struct Phase1SettingsSheet: View {
    @ObservedObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Open Gate & Mode") {
                    Picker("Capture Mode", selection: Binding(
                        get: { appState.captureMode },
                        set: { appState.selectCaptureMode($0) }
                    )) {
                        ForEach(CaptureMode.allCases) { mode in
                            Text(mode.displayTitle).tag(mode)
                        }
                    }

                    if appState.captureMode.isOpenGatePreset {
                        Toggle("Gunakan Dimensi Alternatif (3840 / 2880 / 1920)", isOn: Binding(
                            get: { appState.useAlternateOpenGateSize },
                            set: { appState.setAlternateOpenGateSize($0) }
                        ))
                    }

                    HStack {
                        Text("Sensor Readout")
                        Spacer()
                        Text("\(appState.activeCaptureDimensions.width)×\(appState.activeCaptureDimensions.height)")
                            .font(.system(.body, design: .monospaced))
                            .foregroundColor(.secondary)
                    }

                    HStack {
                        Text("Writer Output")
                        Spacer()
                        Text("\(appState.activeOutputDimensions.width)×\(appState.activeOutputDimensions.height)")
                            .font(.system(.body, design: .monospaced))
                            .foregroundColor(.orange)
                    }
                }

                Section("Codec & Container") {
                    Picker("Container", selection: Binding(
                        get: { appState.container },
                        set: { appState.setContainer($0) }
                    )) {
                        ForEach(VideoContainerOption.allCases) { item in
                            Text(".\(item.fileExtension)").tag(item)
                        }
                    }
                    .pickerStyle(.segmented)

                    Picker("Codec", selection: $appState.codec) {
                        ForEach(VideoCodecOption.allCases) { item in
                            Text(item.label).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Target Bitrate")
                            Spacer()
                            Text("\(Int(appState.bitrateMbps)) Mbps")
                                .font(.system(.body, design: .monospaced))
                                .foregroundColor(.orange)
                        }
                        Slider(
                            value: Binding(
                                get: { appState.bitrateMbps },
                                set: { appState.setBitrate($0) }
                            ),
                            in: 15...150,
                            step: 5
                        )
                        .tint(.orange)
                    }

                    Toggle("Auto-Export ke Photos", isOn: $appState.autoExportToPhotos)

                    Text("Klip utama selalu tersimpan di Files app → On My iPhone → OpenGateCam → Clips. Catatan: ekspor ke Photos tidak menyertakan sidecar .gcsv (Fase 2).")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Section("All Unlocked Formats (\(appState.selectedLens.label))") {
                    ForEach(appState.unlockedFormats) { option in
                        Button {
                            appState.selectUnlockedFormat(option)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(option.summaryLabel)
                                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                        .foregroundColor(.primary)
                                    Text("FOV \(String(format: "%.1f°", option.fieldOfView)) • \(option.pixelFormatName)")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                if appState.captureMode == .allUnlocked &&
                                    appState.selectedUnlockedFormatID == option.id {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundColor(.orange)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("OpenGateCam Setup (Fase 1)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Selesai") {
                        dismiss()
                    }
                }
            }
        }
    }
}
