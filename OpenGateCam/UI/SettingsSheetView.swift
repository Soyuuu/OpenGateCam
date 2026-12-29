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

// MARK: - 5-Tab Dark Settings Modal

struct SettingsSheetView: View {
    @ObservedObject var appState: AppState
    @State var selectedTab: SettingsTab
    @Environment(\.dismiss) private var dismiss

    @State private var showCubeImporter = false
    @State private var showLog2JSONImporter = false
    @State private var showCustomFolderPicker = false

    private let cubeUTType = UTType(filenameExtension: "cube") ?? .data

    var body: some View {
        NavigationStack {
            HStack(spacing: 0) {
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
                            .background(selectedTab == tab ? Color.blue.opacity(0.30) : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()

                    // Current App Version Badge in Settings Sidebar
                    VStack(alignment: .leading, spacing: 2) {
                        Text("OpenGateCam")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(.white.opacity(0.85))
                        Text(AppState.appVersionDisplay)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundColor(.orange)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color.white.opacity(0.05))
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .padding(10)
                .frame(width: 160)
                .background(Color(red: 0.06, green: 0.07, blue: 0.09))

                Divider().background(Color.white.opacity(0.12))

                Group {
                    switch selectedTab {
                    case .recordFormat: recordAndFormatTab
                    case .stabilization: stabilizationTab
                    case .colorLUT: colorAndLUTTab
                    case .audio: audioTab
                    case .monitorSafety: monitorAndSafetyTab
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .navigationTitle("OpenGateCam Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.fontWeight(.semibold)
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
            .fileImporter(
                isPresented: $showCustomFolderPicker,
                allowedContentTypes: [.folder],
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let url = urls.first {
                    appState.setCustomStorageFolder(url: url)
                }
            }
        }
    }

    // MARK: - Tab 1: Record & Format

    private var recordAndFormatTab: some View {
        Form {
            Section("Custom Camera Presets (C1 / C2 / C3)") {
                ForEach(1...3, id: \.self) { slot in
                    let hasSaved = appState.savedPresetSlots.contains(slot)
                    HStack(spacing: 10) {
                        Text("C\(slot)")
                            .font(.system(size: 13, weight: .heavy, design: .monospaced))
                            .foregroundColor(hasSaved ? .cyan : .secondary)
                            .frame(width: 28)

                        Text(hasSaved ? "Tersimpan" : "Kosong")
                            .font(.caption)
                            .foregroundColor(hasSaved ? .primary : .secondary)

                        Spacer()

                        if hasSaved {
                            Button("Load") {
                                appState.loadCameraPreset(slot: slot)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.blue)
                            .controlSize(.small)
                            .disabled(appState.isRecording)
                        }

                        Button("Save") {
                            appState.saveCameraPreset(slot: slot)
                        }
                        .buttonStyle(.bordered)
                        .tint(.orange)
                        .controlSize(.small)

                        if hasSaved {
                            Button(role: .destructive) {
                                appState.clearCameraPreset(slot: slot)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }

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

                Picker("Off-Speed Slow-Mo", selection: $appState.offSpeedConform) {
                    ForEach(OffSpeedConformOption.allCases) { opt in
                        Text(opt.label).tag(opt)
                    }
                }
                .disabled(appState.isRecording)

                if appState.isOffSpeedSlowMoActive, let conform = appState.effectiveOffSpeedConformFPS {
                    Text(String(format: "Aktif: %.0f fps → %.0f fps (%.1f× Slow-Mo, audio otomatis mute).", appState.targetFPS, conform, appState.targetFPS / conform))
                        .font(.caption)
                        .foregroundColor(.cyan)
                }

                HStack {
                    Text("Sensor → Writer")
                    Spacer()
                    Text("\(appState.activeCaptureDimensions.width)×\(appState.activeCaptureDimensions.height) → \(appState.activeOutputDimensions.width)×\(appState.activeOutputDimensions.height)")
                        .font(.system(.caption, design: .monospaced))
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

                Toggle("Time-of-Day Timecode Track (tmcd • .mov)", isOn: $appState.enableTimecodeTrack)
                    .disabled(appState.isRecording)

                HStack {
                    Text("Crash-Safe Fragmented Write")
                    Spacer()
                    Text("Active (Every 5s)")
                        .font(.caption.monospaced())
                        .foregroundColor(.green)
                }
            }

            Section("Folder Penyimpanan & Sync Photos") {
                HStack {
                    Text("Folder Aktif")
                    Spacer()
                    Text(appState.activeStorageFolderName)
                        .font(.caption)
                        .foregroundColor(appState.isUsingCustomFolder ? .cyan : .secondary)
                        .lineLimit(1)
                }

                Button {
                    showCustomFolderPicker = true
                } label: {
                    Label("Pilih Folder Custom (Files / iCloud / SSD)...", systemImage: "folder.badge.plus")
                }
                .disabled(appState.isRecording)

                if appState.isUsingCustomFolder {
                    Button(role: .destructive) {
                        appState.resetStorageFolderToDefault()
                    } label: {
                        Label("Reset ke Default (OpenGateCam/Clips)", systemImage: "arrow.uturn.backward")
                    }
                    .disabled(appState.isRecording)
                }

                Toggle("Sync Photos Bawaan (Tanpa Duplikat)", isOn: Binding(
                    get: { appState.syncPhotosNoDuplicate },
                    set: { enabled in
                        appState.syncPhotosNoDuplicate = enabled
                        if enabled { appState.autoExportToPhotos = false }
                    }
                ))
                Text("Video otomatis disimpan ke Apple Photos (Album OpenGateCam) & duplikat lokal dihapus. Media Player di app tetap sinkron untuk putar/hapus + .gcsv/.gyroflow tetap tersimpan di folder.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                if !appState.syncPhotosNoDuplicate {
                    Toggle("Auto-Salin juga ke Photos (Simpan di Kedua Tempat)", isOn: $appState.autoExportToPhotos)
                }
            }

            Section("Exposure, Auto-Lock & Camera Behavior") {
                Toggle("Expandable ISO (up to 25600)", isOn: Binding(
                    get: { appState.enableExpandableISO },
                    set: { appState.setExpandableISO($0) }
                ))
                Text("Di atas batas hardware sensor (~\(Int(appState.deviceBounds.maxISO))), ISO diperluas hingga 25600 memakai GPU linear gain sebelum kurva Log/Rec.709 (shadow noise lebih terasa, ideal untuk kondisi sangat gelap).")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Toggle("Auto ISO Lock saat Record", isOn: $appState.isoAutoLockOnRecord)
                Toggle("AWB Auto-Lock saat Record", isOn: $appState.awbAutoLockOnRecord)
                Text("Saat mode Auto ISO / AWB aktif, exposure & warna otomatis dikunci begitu tombol Record ditekan agar tidak berubah di tengah klip.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Picker("Slow Shutter Method (< 1/FPS)", selection: Binding(
                    get: { appState.manualParams.slowShutterBackend },
                    set: { backend in
                        appState.updateExposure { $0.slowShutterBackend = backend }
                    }
                )) {
                    ForEach(SlowShutterBackend.allCases) { b in
                        Text(b.label).tag(b)
                    }
                }
                Text("Otomatis aktif saat lu pilih speed lambat (1/4, 1/6, 1/8, 1/12) di menu Manual Shutter.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Toggle("Mirror Preview Front Camera", isOn: Binding(
                    get: { appState.mirrorFrontPreview },
                    set: {
                        appState.mirrorFrontPreview = $0
                        appState.syncPipelineRenderConfig()
                    }
                ))
            }

            Section("Sensor Processing (Mendekati Raw Sensor)") {
                Toggle("Minimal ISP Processing (Clean Sensor)", isOn: Binding(
                    get: { appState.minimalISPProcessing },
                    set: { appState.setMinimalISPProcessing($0) }
                ))
                Text("Mematikan Video HDR, Global Tone Mapping, dan Auto Low-Light Boost agar hasil sedekat mungkin dengan sensor murni.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Toggle("Koreksi Distorsi Lensa 13mm/26mm (Rectilinear)", isOn: Binding(
                    get: { appState.lensDistortionCorrection },
                    set: { appState.setLensDistortionCorrection($0) }
                ))
                Text("Default ON: meluruskan distorsi cembung 13mm/26mm pakai tabel kalibrasi pabrik Apple supaya stabilisasi Gyroflow mulus tanpa efek endet-endet di pinggir layar.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Button {
                    appState.applyMaxRawLikePreset()
                } label: {
                    Label("Apply Max Raw-Like Preset (10-bit All-I 150M)", systemImage: "sparkles")
                }
                .disabled(appState.isRecording)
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
                            if appState.captureMode == .allUnlocked && appState.selectedUnlockedFormatID == option.id {
                                Image(systemName: "checkmark.circle.fill").foregroundColor(.orange)
                            }
                        }
                    }
                    .disabled(appState.isRecording)
                }
            }
        }
    }

    // MARK: - Tab 2: Stabilization & Embedded CAMM / GCSV

    private var stabilizationTab: some View {
        Form {
            Section("Live Still-Lock Adaptive Gyro-EIS") {
                Picker("Live Gyro-EIS", selection: Binding(
                    get: { appState.gyroEISLevel },
                    set: { appState.setGyroEISLevel($0) }
                )) {
                    ForEach(GyroEISLevel.allCases) { level in
                        Text(level.label).tag(level)
                    }
                }
                .pickerStyle(.segmented)

                Text("Still-Lock aktif di semua level (5%/10%/15%) untuk mengunci getaran saat diam seperti tripod, lalu otomatis adaptif saat pan/tilt cepat tanpa delay.")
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
                Picker("Sidecar .gcsv Mode", selection: $appState.gcsvMode) {
                    ForEach(GCSVMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                Text("Disimpan berdampingan: CLIP_XXXX.mov + .gcsv + .gyroflow (auto profil lensa per lensa + Horizon Lock + Top→Bottom readout). Buka file .gyroflow di Gyroflow PC untuk langsung load profil lensa!")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Button {
                    appState.exportGyroflowLensProfilesToFolder()
                } label: {
                    Label("Export 4 Profil Lensa Gyroflow (.json) ke Folder", systemImage: "square.and.arrow.down.on.square")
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

                Picker("IMU Orientation (Landscape Right)", selection: Binding(
                    get: { appState.lensCalibration.orientation },
                    set: { o in appState.updateLensCalibration { $0.orientation = o } }
                )) {
                    Text("XYZ (Default iPhone)").tag("XYZ")
                    Text("xyZ").tag("xyZ")
                    Text("xYz (Front Cam)").tag("xYz")
                    Text("yXZ").tag("yXZ")
                    Text("YxZ").tag("YxZ")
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

    // MARK: - Tab 3: Color, Apple Log 2, Gamma Display Assist & LUT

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

                Toggle("Gamma Display Assist (Log → Rec.709)", isOn: Binding(
                    get: { appState.enableGammaAssist },
                    set: {
                        appState.enableGammaAssist = $0
                        appState.syncPipelineRenderConfig()
                    }
                ))
                Text("Saat merekam Apple Log / Apple Log 2 tanpa LUT, viewfinder menampilkan warna Rec.709 yang natural sementara file rekaman tetap Log bersih.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Picker("Embed LUT (Metadata / Player)", selection: $appState.embedLUTMode) {
                    ForEach(EmbedLUTMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .disabled(appState.isRecording)

                Text("Non-destruktif (seperti mcpro24fps): file video tetap Log murni di DaVinci Resolve. 'Editable Meta-LUT Only' menanam resep kurva Log di metadata; 'Display LUT x33' menanam 3D LUT 33³ + sidecar .cube untuk preview Rec.709 di Media Player & ekspor cepat ke Resolve.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Picker("Video Metadata Tag", selection: Binding(
                    get: { appState.colorMetadata },
                    set: { appState.setColorMetadata($0) }
                )) {
                    ForEach(ColorMetadataTag.allCases) { tag in
                        Text(tag.label).tag(tag)
                    }
                }
                .disabled(appState.isRecording)

                Text("Pilih 'BT.2020 PQ' atau 'BT.2020 HLG' (wajib HEVC 10-bit) agar Photos iPhone, QuickTime & VLC otomatis menarik kontras/warna saat diputar, sementara pixel di DaVinci Resolve tetap 100% Log murni.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Picker("Digital Black Pro-Mist (Bloom)", selection: Binding(
                    get: { appState.blackProMistLevel },
                    set: {
                        appState.blackProMistLevel = $0
                        appState.syncPipelineRenderConfig()
                    }
                )) {
                    ForEach(BlackProMistLevel.allCases) { lvl in
                        Text(lvl.label).tag(lvl)
                    }
                }

                if appState.blackProMistLevel != .off {
                    Toggle("Bake Pro-Mist ke File Video", isOn: Binding(
                        get: { appState.blackProMistBakeToRecord },
                        set: {
                            appState.blackProMistBakeToRecord = $0
                            appState.syncPipelineRenderConfig()
                        }
                    ))
                    Text("Dihitung di linear light sebelum kurva Apple Log 10-bit. Jika Bake ON, efek glow lembut ikut permanen ke rekaman seperti filter kaca asli.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                if appState.colorProfile == .appleLog2Slot {
                    HStack {
                        Text("Apple Log 2 Curve")
                        Spacer()
                        Text(appState.appleLog2CustomSlot?.name ?? "Built-In Official (Apple Wide Gamut)")
                            .font(.caption)
                            .foregroundColor(.green)
                    }
                    HStack {
                        Button {
                            showLog2JSONImporter = true
                        } label: {
                            Label("Custom JSON Override", systemImage: "doc.badge.plus")
                        }
                        if appState.appleLog2CustomSlot != nil {
                            Spacer()
                            Button("Reset Official") {
                                appState.resetAppleLog2ToBuiltIn()
                            }
                            .foregroundColor(.orange)
                        }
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
                            Text("None (Matikan LUT)").foregroundColor(.primary)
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
                                    Text(url.deletingPathExtension().lastPathComponent).foregroundColor(.primary)
                                    Spacer()
                                    if appState.activeLUT?.fileURL == url {
                                        Text("\(appState.activeLUT?.size ?? 33)³")
                                            .font(.caption.monospaced())
                                            .foregroundColor(.orange)
                                        Image(systemName: "checkmark.circle.fill").foregroundColor(.orange)
                                    }
                                }
                            }
                            Button(role: .destructive) {
                                appState.deleteSavedLUT(url: url)
                            } label: {
                                Image(systemName: "trash").foregroundColor(.red)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Tab 4: Audio

    private var audioTab: some View {
        Form {
            Section("Microphone Mode") {
                HStack {
                    Text("Active Mic")
                    Spacer()
                    Text(appState.activeAudioInputName)
                        .foregroundColor(.orange)
                        .lineLimit(1)
                }

                if let extName = appState.externalAudioInputName {
                    HStack {
                        Label("Mic Eksternal Terdeteksi", systemImage: "cable.connector")
                            .foregroundColor(.cyan)
                        Spacer()
                        Text(extName)
                            .font(.caption)
                            .foregroundColor(.green)
                    }
                }

                ForEach(MicModeOption.allCases) { mode in
                    Button {
                        appState.setMicMode(mode)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: iconForMicMode(mode))
                                .foregroundColor(appState.micMode == mode ? .cyan : .secondary)
                                .frame(width: 22)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(mode.label)
                                    .foregroundColor(.primary)
                                Text(mode.subtitle)
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            if appState.micMode == mode {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(.cyan)
                            }
                        }
                    }
                }
            }

            Section("Audio Format, Auto AGC & DSP Protection") {
                Picker("Audio Format", selection: $appState.audioCodec) {
                    ForEach(AudioCodecOption.allCases) { opt in
                        Text(opt.label).tag(opt)
                    }
                }
                .disabled(appState.isRecording)

                Toggle("Auto Audio Level (Apple Camera AGC)", isOn: Binding(
                    get: { appState.audioAutoLevel },
                    set: { appState.setAudioAutoLevel($0) }
                ))
                Text("Default ON: mengikuti auto-level bawaan iPhone (otomatis adaptif dari ngobrol pelan sampai konser).")
                    .font(.caption)
                    .foregroundColor(.secondary)

                if !appState.audioAutoLevel {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Manual Input Gain / Trim")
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
                }

                Picker("Low-Cut Wind Filter", selection: Binding(
                    get: { appState.audioLowCut },
                    set: { appState.setAudioLowCut($0) }
                )) {
                    ForEach(AudioLowCutOption.allCases) { opt in
                        Text(opt.label).tag(opt)
                    }
                }

                Toggle("Anti-Clip Limiter (-1.5 dBFS)", isOn: Binding(
                    get: { appState.enableAudioLimiter },
                    set: { appState.setAudioLimiter($0) }
                ))
            }

            Section("Live Monitoring & Music Playback") {
                Toggle("Live Headphone Monitor (Kabel / Bluetooth)", isOn: Binding(
                    get: { appState.enableHeadphoneMonitor },
                    set: { appState.setHeadphoneMonitor($0) }
                ))
                HStack {
                    Text("Output Monitor")
                    Spacer()
                    Text(appState.isHeadphoneOutputConnected ? appState.activeAudioOutputName : "Earphone belum terhubung")
                        .font(.caption)
                        .foregroundColor(appState.isHeadphoneOutputConnected ? .green : .secondary)
                }

                Toggle("Tetap Putar Musik Saat Rekam (Mix Audio)", isOn: Binding(
                    get: { appState.mixBackgroundMusic },
                    set: { appState.setMixBackgroundMusic($0) }
                ))
                Text("Memungkinkan Spotify / Apple Music tetap menyala saat menekan Record.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                HStack {
                    Text("Sample Rate")
                    Spacer()
                    Text("48.0 kHz").font(.system(.body, design: .monospaced)).foregroundColor(.secondary)
                }
            }
        }
    }

    private func iconForMicMode(_ mode: MicModeOption) -> String {
        switch mode {
        case .auto: return "sparkles"
        case .stereoFull: return "waveform.circle.fill"
        case .backMic: return "iphone.rear.camera"
        case .frontMic: return "person.wave.2.fill"
        case .external: return "cable.connector"
        }
    }

    // MARK: - Tab 5: Monitor, Viewfinder Resolution & Safety

    private var monitorAndSafetyTab: some View {
        Form {
            Section("Focus & Subject Tracking") {
                Toggle("Subject Tracking saat Tap (Vision ANE)", isOn: Binding(
                    get: { appState.subjectTrackingEnabled },
                    set: { appState.setSubjectTrackingEnabled($0) }
                ))
                Text("Jika OFF, tap layar menjadi Tap-to-Focus biasa (beban Vision 0% — paling dingin untuk rekam durasi panjang).")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Picker("Focus Area", selection: Binding(
                    get: { appState.manualParams.focusAreaMode },
                    set: { appState.setFocusAreaMode($0) }
                )) {
                    ForEach(FocusAreaMode.allCases) { area in
                        Text(area.label).tag(area)
                    }
                }

                Picker("Jangkauan Fokus (Focus Range)", selection: Binding(
                    get: { appState.manualParams.focusRange },
                    set: { appState.setFocusRange($0) }
                )) {
                    ForEach(FocusRangeOption.allCases) { r in
                        Text(r.label).tag(r)
                    }
                }

                Toggle("Smooth Cinema Auto-Focus", isOn: Binding(
                    get: { appState.manualParams.smoothAutoFocus },
                    set: { appState.setSmoothAutoFocus($0) }
                ))

                Picker("Rack Focus A ↔ B Duration", selection: $appState.rackFocusDuration) {
                    Text("0.5s").tag(0.5)
                    Text("1.0s").tag(1.0)
                    Text("1.5s").tag(1.5)
                    Text("2.0s").tag(2.0)
                    Text("3.0s").tag(3.0)
                }
            }

            Section("Viewfinder Resolution (Smoothness & Thermal)") {
                Picker("Preview Resolution", selection: $appState.viewfinderResolution) {
                    ForEach(ViewfinderResolutionOption.allCases) { opt in
                        Text(opt.shortLabel).tag(opt)
                    }
                }
                .pickerStyle(.segmented)

                Text("Menurunkan resolusi viewfinder (misal 720p atau 360p) membuat preview jauh lebih smooth & dingin di iPhone 11 Pro tanpa mengurangi resolusi file rekaman.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("Monitor Scope & EV Metering") {
                Toggle("Tampilkan Monitor Scope", isOn: Binding(
                    get: { appState.showMonitorScope },
                    set: {
                        appState.showMonitorScope = $0
                        appState.syncPipelineRenderConfig()
                    }
                ))

                if appState.showMonitorScope {
                    Picker("Scope Type", selection: Binding(
                        get: { appState.scopeType == .off ? .histogram : appState.scopeType },
                        set: {
                            appState.scopeType = $0
                            appState.syncPipelineRenderConfig()
                        }
                    )) {
                        ForEach([ScopeType.histogram, .waveform, .rgbParade]) { s in
                            Text(s.label).tag(s)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Toggle("Tampilkan EV Light Meter (-3..+3 EV)", isOn: $appState.showEVMeter)
                Toggle("Virtual Horizon / Waterpass Elektronik", isOn: $appState.showVirtualHorizon)
            }

            Section("Hardware Triggers, OLED Dimmer & External Monitor") {
                Toggle("Tombol Volume / AirPods untuk Record", isOn: $appState.enableVolumeButtonRecord)
                Text("Gunakan tombol fisik Volume Up/Down, remote Bluetooth, atau tangkai AirPods untuk Start/Stop Record.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Picker("Auto-Dim Layar OLED saat Rekam", selection: $appState.autoDimOLEDAfterSeconds) {
                    Text("Off").tag(0)
                    Text("15 detik").tag(15)
                    Text("30 detik").tag(30)
                }

                HStack {
                    Text("HDMI / AirPlay Clean Feed")
                    Spacer()
                    Text(appState.externalMonitorManager.isExternalConnected ? "Connected (Clean Feed)" : "Standby")
                        .font(.caption.monospaced())
                        .foregroundColor(appState.externalMonitorManager.isExternalConnected ? .green : .secondary)
                }
            }

            Section("Assist Overlays (Preview Only)") {
                Toggle("Zebra Stripes", isOn: Binding(
                    get: { appState.enableZebra },
                    set: { appState.enableZebra = $0; appState.syncPipelineRenderConfig() }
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
                                set: { appState.zebraThresholdPercent = $0; appState.syncPipelineRenderConfig() }
                            ),
                            in: 70...100,
                            step: 5
                        )
                        .tint(.orange)
                    }
                }

                Toggle("Focus Peaking", isOn: Binding(
                    get: { appState.enablePeaking },
                    set: { appState.enablePeaking = $0; appState.syncPipelineRenderConfig() }
                ))

                if appState.enablePeaking {
                    Picker("Peaking Color", selection: Binding(
                        get: { appState.peakingColor },
                        set: { appState.peakingColor = $0; appState.syncPipelineRenderConfig() }
                    )) {
                        ForEach(FocusPeakingColor.allCases) { color in
                            Text(color.label).tag(color)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Toggle("False Color (Exposure IRE)", isOn: Binding(
                    get: { appState.enableFalseColor },
                    set: { appState.enableFalseColor = $0; appState.syncPipelineRenderConfig() }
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
                    set: { appState.recordPriorityThrottle = $0; appState.syncPipelineRenderConfig() }
                ))

                HStack {
                    Text("Thermal State")
                    Spacer()
                    HStack(spacing: 6) {
                        Image(systemName: appState.thermalLevel.icon)
                            .foregroundColor(appState.thermalLevel.color)
                        Text(appState.thermalLevel.rawValue)
                            .font(.system(.body, design: .monospaced))
                            .foregroundColor(appState.thermalLevel.color)
                    }
                }
            }

            Section("About OpenGateCam") {
                HStack {
                    Text("Version")
                    Spacer()
                    Text(AppState.appVersionDisplay)
                        .font(.system(.body, design: .monospaced))
                        .foregroundColor(.orange)
                }
                HStack {
                    Text("Target Hardware")
                    Spacer()
                    Text("iPhone 11 Pro (A13 • iOS 17+)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }
    }

    private func formatFPSLabel(_ fps: Double) -> String {
        abs(fps.rounded() - fps) < 0.05 ? "\(Int(fps.rounded())) fps" : String(format: "%.2f fps", fps)
    }
}
