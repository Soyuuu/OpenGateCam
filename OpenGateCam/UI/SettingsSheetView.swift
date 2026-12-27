import SwiftUI
import UniformTypeIdentifiers

// MARK: - Settings Tab Selection

enum SettingsTab: String, CaseIterable, Identifiable {
    case recordFormat = "Record"
    case stabilization = "Stabilization"
    case colorLUT = "Color & LUT"
    case audio = "Audio"
    case monitorSafety = "Monitor"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .recordFormat: return "film"
        case .stabilization: return "gyroscope"
        case .colorLUT: return "paintpalette"
        case .audio: return "waveform"
        case .monitorSafety: return "display"
        }
    }
}

// MARK: - 5-Tab Dark Settings Modal (SPEC 7.3)

struct SettingsSheetView: View {
    @ObservedObject var appState: AppState
    @State var selectedTab: SettingsTab
    @Environment(\.dismiss) private var dismiss

    @State private var showCubeImporter = false
    @State private var showLog2JSONImporter = false

    private let cubeUTType = UTType(filenameExtension: "cube") ?? .data

    var body: some View {
        NavigationStack {
            HStack(spacing: 0) {
                // Left Sidebar Tab Rail (Landscape-friendly Blackmagic modal layout)
                VStack(spacing: 6) {
                    ForEach(SettingsTab.allCases) { tab in
                        Button {
                            selectedTab = tab
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: tab.icon)
                                    .font(.system(size: 14, weight: .semibold))
                                    .frame(width: 20)
                                Text(tab.rawValue)
                                    .font(.system(size: 13, weight: .semibold))
                                Spacer()
                            }
                            .foregroundColor(selectedTab == tab ? .white : .white.opacity(0.6))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 11)
                            .background(
                                selectedTab == tab
                                    ? Color.blue.opacity(0.30)
                                    : Color.clear
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                }
                .padding(10)
                .frame(width: 165)
                .background(Color(red: 0.06, green: 0.07, blue: 0.09))

                Divider()
                    .background(Color.white.opacity(0.12))

                // Active Tab Form Content
                Group {
                    switch selectedTab {
                    case .recordFormat:
                        recordAndFormatTab
                    case .stabilization:
                        stabilizationTab
                    case .colorLUT:
                        colorAndLUTTab
                    case .audio:
                        audioTab
                    case .monitorSafety:
                        monitorAndSafetyTab
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .navigationTitle("OpenGateCam Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
            .fileImporter(
                isPresented: $showCubeImporter,
                allowedContentTypes: [cubeUTType, .data],
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let url = urls.first {
                    appState.importCubeLUT(from: url)
                }
            }
            .fileImporter(
                isPresented: $showLog2JSONImporter,
                allowedContentTypes: [.json],
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let url = urls.first {
                    appState.importAppleLog2JSON(from: url)
                }
            }
        }
    }

    // MARK: - Tab 1: Record & Format (Open Gate 4:3 + 16:9 + All Unlocked + Codec/Bitrate/GOP)

    private var recordAndFormatTab: some View {
        Form {
            Section("Aspect Ratio & Resolution Preset") {
                Picker("Capture Mode", selection: Binding(
                    get: { appState.captureMode },
                    set: { appState.selectCaptureMode($0) }
                )) {
                    ForEach(CaptureMode.allCases) { mode in
                        Text(mode.displayTitle).tag(mode)
                    }
                }
                .disabled(appState.isRecording)

                if appState.captureMode.isOpenGatePreset {
                    Toggle("Dimensi Alternatif (3840 / 2880 / 1920)", isOn: Binding(
                        get: { appState.useAlternateOpenGateSize },
                        set: { appState.setAlternateOpenGateSize($0) }
                    ))
                    .disabled(appState.isRecording)
                }

                Picker("Frame Rate (FPS)", selection: Binding(
                    get: { appState.targetFPS },
                    set: { appState.selectFPS($0) }
                )) {
                    ForEach(appState.supportedFPSPresets, id: \.self) { fps in
                        Text(formatFPSLabel(fps)).tag(fps)
                    }
                }
                .disabled(appState.isRecording)

                HStack {
                    Text("Sensor Readout")
                    Spacer()
                    Text("\(appState.activeCaptureDimensions.width)×\(appState.activeCaptureDimensions.height) (\(appState.activePixelFormatLabel))")
                        .font(.system(.callout, design: .monospaced))
                        .foregroundColor(.secondary)
                }

                HStack {
                    Text("Output Writer")
                    Spacer()
                    Text("\(appState.activeOutputDimensions.width)×\(appState.activeOutputDimensions.height)")
                        .font(.system(.callout, design: .monospaced))
                        .foregroundColor(.orange)
                }
            }

            Section("Codec, Bitrate & Container") {
                Picker("Container", selection: Binding(
                    get: { appState.container },
                    set: { appState.setContainer($0) }
                )) {
                    ForEach(VideoContainerOption.allCases) { c in
                        Text(".\(c.fileExtension)").tag(c)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(appState.isRecording)

                Picker("Codec", selection: $appState.codec) {
                    ForEach(VideoCodecOption.allCases) { c in
                        Text(c.label).tag(c)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(appState.isRecording)

                if appState.codec == .hevc10Bit {
                    Text("HEVC 10-bit (Main10) memakai pixel buffer x420 zero-copy — direkomendasikan untuk Apple Log.")
                        .font(.caption)
                        .foregroundColor(.cyan)
                }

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
                    .disabled(appState.isRecording)
                }

                Picker("GOP Keyframe Interval", selection: $appState.gopLength) {
                    ForEach(GOPLengthOption.allCases) { gop in
                        Text(gop.label).tag(gop)
                    }
                }
                .disabled(appState.isRecording)

                Toggle("Auto-Export ke Photos", isOn: $appState.autoExportToPhotos)
                Text("Klip utama & sidecar .gcsv selalu tersimpan di Files app → OpenGateCam/Clips. Ekspor via Photos akan membuang file .gcsv.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("Slow Shutter (2 Mode)") {
                Picker("Mode", selection: Binding(
                    get: { appState.manualParams.slowShutterMode },
                    set: { mode in
                        appState.updateManualParams { $0.slowShutterMode = mode }
                    }
                )) {
                    ForEach(SlowShutterMode.allCases) { m in
                        Text(m.label).tag(m)
                    }
                }

                if appState.manualParams.slowShutterMode == .nativeStepPrint {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Step-Print FPS (Physical Exposure)")
                            Spacer()
                            Text("\(Int(appState.manualParams.stepPrintFPS)) fps (1/\(Int(appState.manualParams.stepPrintFPS))s)")
                                .font(.system(.callout, design: .monospaced))
                                .foregroundColor(.orange)
                        }
                        Slider(
                            value: Binding(
                                get: { appState.manualParams.stepPrintFPS },
                                set: { val in appState.updateManualParams { $0.stepPrintFPS = val } }
                            ),
                            in: max(2.0, appState.deviceBounds.minFrameRate)...15.0,
                            step: 1.0
                        )
                        .tint(.orange)
                    }
                } else if appState.manualParams.slowShutterMode == .temporalBlend {
                    Stepper(
                        "Blend Frames (N): \(appState.manualParams.temporalBlendFrames)",
                        value: Binding(
                            get: { appState.manualParams.temporalBlendFrames },
                            set: { val in appState.updateManualParams { $0.temporalBlendFrames = val } }
                        ),
                        in: 2...12
                    )
                    Text("Direkomendasikan di 2K/3K untuk suhu & RAM 4 GB optimal di iPhone 11 Pro.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Section("All Unlocked Formats (\(appState.selectedLens.focalLengthLabel) \(appState.selectedLens.label))") {
                ForEach(appState.unlockedFormats) { option in
                    Button {
                        appState.selectUnlockedFormat(option)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(option.summaryLabel)
                                    .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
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
                    .disabled(appState.isRecording)
                }
            }
        }
    }

    // MARK: - Tab 2: Stabilization (Custom Gyro-EIS + Native 16:9 ISP + Gyroflow .gcsv)

    private var stabilizationTab: some View {
        Form {
            Section("Modul 2: Custom App Gyro-EIS (Open Gate & 16:9)") {
                Picker("Live Gyro-EIS", selection: Binding(
                    get: { appState.gyroEISLevel },
                    set: { appState.setGyroEISLevel($0) }
                )) {
                    ForEach(GyroEISLevel.allCases) { level in
                        Text(level.label).tag(level)
                    }
                }
                .pickerStyle(.segmented)

                Text("Di 3K (3072×2304) & 2K (2048×1536) Open Gate, crop 5%–15% tetap mengambil dari sensor 4032×3024 tanpa upscaling.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("Apple Native ISP Stabilization (16:9 Fallback)") {
                if appState.isOpenGateActive {
                    HStack {
                        Text("Native ISP Stabilization")
                        Spacer()
                        Text("Locked Off (Open Gate 4:3)")
                            .font(.caption)
                            .foregroundColor(.orange)
                    }
                    Text("ISP stabilization dinonaktifkan otomatis di 4:3 penuh agar sesi AVFoundation tidak crash. Pindah ke 16:9 untuk membukanya.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    Picker("Native ISP Mode", selection: Binding(
                        get: { appState.nativeISPStabilization },
                        set: { appState.setNativeISPStabilization($0) }
                    )) {
                        ForEach(appState.supportedNativeStabilizations) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .disabled(appState.isRecording)
                }
            }

            Section("Sidecar Gyroflow `.gcsv` v1.3") {
                Picker("Mode .gcsv", selection: $appState.gcsvMode) {
                    ForEach(GCSVMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                HStack {
                    Text("Status Sidecar Saat Ini")
                    Spacer()
                    Text(appState.isGCSVReady ? "READY (Akan direkam)" : "NONAKTIF")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(appState.isGCSVReady ? .green : .secondary)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Readout Time (\(appState.selectedLens.label))")
                        Spacer()
                        Text(String(format: "%.1f ms", appState.lensCalibration.readoutTimeMs))
                            .font(.system(.callout, design: .monospaced))
                            .foregroundColor(.orange)
                    }
                    Slider(
                        value: Binding(
                            get: { appState.lensCalibration.readoutTimeMs },
                            set: { v in appState.updateLensCalibration { $0.readoutTimeMs = v } }
                        ),
                        in: 0.0...30.0,
                        step: 0.5
                    )
                    .tint(.orange)
                }

                Picker("Readout Direction", selection: Binding(
                    get: { appState.lensCalibration.readoutDirection },
                    set: { d in appState.updateLensCalibration { $0.readoutDirection = d } }
                )) {
                    ForEach(ReadoutDirection.allCases) { dir in
                        Text(dir.label).tag(dir)
                    }
                }

                Picker("IMU Orientation", selection: Binding(
                    get: { appState.lensCalibration.orientation },
                    set: { o in appState.updateLensCalibration { $0.orientation = o } }
                )) {
                    Text("YxZ (Default iPhone)").tag("YxZ")
                    Text("XYZ").tag("XYZ")
                    Text("yXz").tag("yXz")
                    Text("YxZ (Inverted: yxZ)").tag("yxZ")
                }
            }

            Section("Kalibrasi Axis Gyro-EIS (Landscape Right)") {
                axisCalibrationRows(isLeft: false, config: appState.axisConfigRight)
            }

            Section("Kalibrasi Axis Gyro-EIS (Landscape Left)") {
                axisCalibrationRows(isLeft: true, config: appState.axisConfigLeft)
            }
        }
    }

    @ViewBuilder
    private func axisCalibrationRows(isLeft: Bool, config: AxisSignConfig) -> some View {
        Toggle("Invert Pitch (Atas/Bawah)", isOn: Binding(
            get: { config.pitchSign < 0 },
            set: { inv in appState.updateAxisConfig(isLandscapeLeft: isLeft) { $0.pitchSign = inv ? -1.0 : 1.0 } }
        ))
        Toggle("Invert Yaw (Kiri/Kanan)", isOn: Binding(
            get: { config.yawSign < 0 },
            set: { inv in appState.updateAxisConfig(isLandscapeLeft: isLeft) { $0.yawSign = inv ? -1.0 : 1.0 } }
        ))
        Toggle("Invert Roll (Miring)", isOn: Binding(
            get: { config.rollSign < 0 },
            set: { inv in appState.updateAxisConfig(isLandscapeLeft: isLeft) { $0.rollSign = inv ? -1.0 : 1.0 } }
        ))
        Toggle("Swap Pitch / Yaw Axes", isOn: Binding(
            get: { config.swapPitchYaw },
            set: { sw in appState.updateAxisConfig(isLandscapeLeft: isLeft) { $0.swapPitchYaw = sw } }
        ))
    }

    // MARK: - Tab 3: Color & LUT

    private var colorAndLUTTab: some View {
        Form {
            Section("Color Profile & Software Log") {
                Picker("Color Profile", selection: Binding(
                    get: { appState.colorProfile },
                    set: { appState.setColorProfile($0) }
                )) {
                    ForEach(ColorProfileOption.allCases) { p in
                        Text(p.label).tag(p)
                    }
                }

                Picker("Video Metadata Tag", selection: Binding(
                    get: { appState.colorMetadata },
                    set: {
                        appState.colorMetadata = $0
                        appState.syncPipelineRenderConfig()
                    }
                )) {
                    ForEach(ColorMetadataTag.allCases) { tag in
                        Text(tag.label).tag(tag)
                    }
                }
                .disabled(appState.isRecording)

                if appState.colorProfile == .appleLog2Slot {
                    HStack {
                        Text("Apple Log 2 JSON Slot")
                        Spacer()
                        Text(appState.appleLog2SlotLoaded?.name ?? "Belum diimpor (Fallback: Gen 1)")
                            .font(.caption)
                            .foregroundColor(appState.appleLog2SlotLoaded != nil ? .green : .orange)
                    }

                    Button {
                        showLog2JSONImporter = true
                    } label: {
                        Label("Import Konstanta Apple Log 2 (.json)", systemImage: "doc.badge.plus")
                    }
                }
            }

            Section("3D LUT (.cube 17 / 33 / 65-point)") {
                Picker("LUT Mode", selection: Binding(
                    get: { appState.lutMode },
                    set: {
                        appState.lutMode = $0
                        appState.syncPipelineRenderConfig()
                    }
                )) {
                    ForEach(LUTApplicationMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }

                Button {
                    showCubeImporter = true
                } label: {
                    Label("Import File .cube dari Files App", systemImage: "cube.transparent")
                }

                if appState.savedLUTURLs.isEmpty {
                    Text("Belum ada LUT tersimpan di Documents/LUTs/.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    Button {
                        appState.selectSavedLUT(url: nil)
                    } label: {
                        HStack {
                            Text("None (Matikan LUT)")
                                .foregroundColor(.primary)
                            Spacer()
                            if appState.activeLUT == nil {
                                Image(systemName: "checkmark").foregroundColor(.orange)
                            }
                        }
                    }

                    ForEach(appState.savedLUTURLs, id: \.self) { url in
                        HStack {
                            Button {
                                appState.selectSavedLUT(url: url)
                            } label: {
                                HStack {
                                    Text(url.deletingPathExtension().lastPathComponent)
                                        .foregroundColor(.primary)
                                    Spacer()
                                    if appState.activeLUT?.fileURL == url {
                                        Text("\(appState.activeLUT?.size ?? 33)³")
                                            .font(.caption.monospaced())
                                            .foregroundColor(.orange)
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundColor(.orange)
                                    }
                                }
                            }
                            Button(role: .destructive) {
                                appState.deleteSavedLUT(url: url)
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundColor(.red)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Tab 4: Audio & External Mic

    private var audioTab: some View {
        Form {
            Section("Input Route (Lightning / USB / Built-In / BT)") {
                HStack {
                    Text("Active Mic")
                    Spacer()
                    Text(appState.activeAudioInputName)
                        .foregroundColor(.orange)
                }

                ForEach(appState.audioInputs) { input in
                    Button {
                        appState.selectAudioInput(uid: input.id)
                    } label: {
                        HStack {
                            Image(systemName: input.isExternal ? "cable.connector" : "iphone")
                                .foregroundColor(input.isExternal ? .cyan : .white)
                            VStack(alignment: .leading) {
                                Text(input.name)
                                    .foregroundColor(.primary)
                                Text(input.portType)
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            if appState.activeAudioInputName.localizedCaseInsensitiveContains(input.name) {
                                Image(systemName: "checkmark").foregroundColor(.orange)
                            }
                        }
                    }
                }
            }

            if !appState.audioDataSources.isEmpty {
                Section("Built-In Mic Data Source & Polar Pattern") {
                    ForEach(appState.audioDataSources) { ds in
                        Button {
                            appState.selectAudioDataSource(id: ds.id)
                        } label: {
                            HStack {
                                Text(ds.name).foregroundColor(.primary)
                                if let polar = ds.polarPattern {
                                    Text("(\(polar))")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                if appState.selectedAudioDataSourceID == ds.id {
                                    Image(systemName: "checkmark").foregroundColor(.orange)
                                }
                            }
                        }
                    }
                }
            }

            Section("Sample Rate & Gain Trim") {
                HStack {
                    Text("Sample Rate")
                    Spacer()
                    Text("48.0 kHz")
                        .font(.system(.body, design: .monospaced))
                        .foregroundColor(.secondary)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Input Gain / Meter Trim")
                        Spacer()
                        Text(String(format: "%+.1f dB", appState.audioGainTrimDB))
                            .font(.system(.body, design: .monospaced))
                            .foregroundColor(.orange)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(appState.audioGainTrimDB) },
                            set: { appState.setAudioGainTrim(Float($0)) }
                        ),
                        in: -18.0...18.0,
                        step: 0.5
                    )
                    .tint(.orange)
                }

                Text("Hot-Plug Protection aktif: jika mic eksternal tercabut saat rekam, otomatis beralih ke mic internal tanpa memutus video.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }

    // MARK: - Tab 5: Monitor & Safety

    private var monitorAndSafetyTab: some View {
        Form {
            Section("Scopes (320×240 Hardware Cap)") {
                Picker("Scope Type", selection: Binding(
                    get: { appState.scopeType },
                    set: {
                        appState.scopeType = $0
                        appState.syncPipelineRenderConfig()
                    }
                )) {
                    ForEach(ScopeType.allCases) { s in
                        Text(s.label).tag(s)
                    }
                }
                .pickerStyle(.segmented)
            }

            Section("Assist Overlays (Preview Only — Never Recorded)") {
                Toggle("Zebra Stripes", isOn: Binding(
                    get: { appState.enableZebra },
                    set: {
                        appState.enableZebra = $0
                        appState.syncPipelineRenderConfig()
                    }
                ))

                if appState.enableZebra {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Zebra Threshold")
                            Spacer()
                            Text("\(Int(appState.zebraThresholdPercent))% IRE")
                                .font(.system(.callout, design: .monospaced))
                                .foregroundColor(.orange)
                        }
                        Slider(
                            value: Binding(
                                get: { appState.zebraThresholdPercent },
                                set: {
                                    appState.zebraThresholdPercent = $0
                                    appState.syncPipelineRenderConfig()
                                }
                            ),
                            in: 70...100,
                            step: 5
                        )
                        .tint(.orange)
                    }
                }

                Toggle("Focus Peaking", isOn: Binding(
                    get: { appState.enablePeaking },
                    set: {
                        appState.enablePeaking = $0
                        appState.syncPipelineRenderConfig()
                    }
                ))

                if appState.enablePeaking {
                    Picker("Peaking Color", selection: Binding(
                        get: { appState.peakingColor },
                        set: {
                            appState.peakingColor = $0
                            appState.syncPipelineRenderConfig()
                        }
                    )) {
                        ForEach(FocusPeakingColor.allCases) { color in
                            Text(color.label).tag(color)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Toggle("False Color (Exposure IRE)", isOn: Binding(
                    get: { appState.enableFalseColor },
                    set: {
                        appState.enableFalseColor = $0
                        appState.syncPipelineRenderConfig()
                    }
                ))

                Picker("Frame Guides", selection: $appState.frameGuide) {
                    ForEach(FrameGuideOption.allCases) { guide in
                        Text(guide.label).tag(guide)
                    }
                }

                Picker("Shutter Readout Unit", selection: $appState.shutterDisplayUnit) {
                    ForEach(ShutterDisplayUnit.allCases) { unit in
                        Text(unit.label).tag(unit)
                    }
                }
                .pickerStyle(.segmented)
            }

            Section("Thermal Guardrail (iPhone 11 Pro A13)") {
                Toggle("Record Priority (Thermal Auto-Throttle)", isOn: Binding(
                    get: { appState.recordPriorityThrottle },
                    set: {
                        appState.recordPriorityThrottle = $0
                        appState.syncPipelineRenderConfig()
                    }
                ))

                HStack {
                    Text("Thermal State")
                    Spacer()
                    HStack(spacing: 6) {
                        Circle()
                            .fill(appState.thermalLevel.color)
                            .frame(width: 9, height: 9)
                        Text(appState.thermalLevel.rawValue)
                            .font(.system(.body, design: .monospaced))
                            .foregroundColor(appState.thermalLevel.color)
                    }
                }

                Text("Saat suhu mencapai HOT/CRIT, Waveform/Parade otomatis dinonaktifkan dan preview diturunkan ke 30 fps agar encoder AVAssetWriter bebas drop frame.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }

    private func formatFPSLabel(_ fps: Double) -> String {
        if abs(fps.rounded() - fps) < 0.05 {
            return "\(Int(fps.rounded())) fps"
        }
        return String(format: "%.2f fps", fps)
    }
}
