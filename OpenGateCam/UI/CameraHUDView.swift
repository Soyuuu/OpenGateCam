import SwiftUI
import UIKit

// MARK: - Interactive Floating HUD Drawer Identifiers

private enum ActiveHUDTray: Equatable {
    case lens
    case fps
    case shutter
    case iso
    case wb
    case tint
    case format
    case focus
    case exposureSlow
    case assistGuides
    case audioQuick
}

// MARK: - Blackmagic Camera-Inspired Landscape HUD

struct CameraHUDView: View {
    @ObservedObject var appState: AppState

    @State private var activeTray: ActiveHUDTray?
    @State private var presentedSettingsTab: SettingsTab?
    @State private var showMediaBrowser = false

    private var sourceAspectRatio: CGFloat {
        let w = CGFloat(max(1, appState.activeCaptureDimensions.width))
        let h = CGFloat(max(1, appState.activeCaptureDimensions.height))
        return w / h
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if appState.permissionState == .denied {
                permissionDeniedOverlay
            } else {
                HStack(spacing: 0) {
                    // 1. Main Camera Viewfinder + Top/Bottom Blackmagic HUD
                    viewfinderPane
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    // 2. Right Inner Dark Tool Strip (Guides, Focus, Exposure, REC, Lock, LUT, EIS)
                    rightToolStrip

                    // 3. Far-Right Blackmagic Navigation Sidebar (Camera, Media, Gyro, Settings)
                    rightNavigationSidebar
                }
                .ignoresSafeArea(.container, edges: [.trailing, .top, .bottom])
            }
        }
        .sheet(item: $presentedSettingsTab) { tab in
            SettingsSheetView(appState: appState, selectedTab: tab)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showMediaBrowser) {
            MediaBrowserView(appState: appState)
                .preferredColorScheme(.dark)
        }
    }

    // MARK: - Main Viewfinder Pane

    private var viewfinderPane: some View {
        ZStack {
            // Live Zero-Copy Metal Preview
            GeometryReader { geo in
                MetalPreviewView(
                    pipeline: appState.metalPipeline,
                    preferredFPS: appState.previewPreferredFPS
                )
                .contentShape(Rectangle())
                .onTapGesture { location in
                    if activeTray != nil {
                        withAnimation(.easeOut(duration: 0.16)) { activeTray = nil }
                    } else if geo.size.width > 0, geo.size.height > 0 {
                        let pt = CGPoint(
                            x: min(max(location.x / geo.size.width, 0.0), 1.0),
                            y: min(max(location.y / geo.size.height, 0.0), 1.0)
                        )
                        appState.cameraEngine.setPointOfInterest(pt)
                    }
                }
            }

            // Viewport Frame Guides (Rule of Thirds / 2.39:1 / 16:9 / 1:1 / 9:16)
            FrameGuidesOverlayView(
                guide: appState.frameGuide,
                sourceAspectRatio: sourceAspectRatio
            )

            // Subtle Top & Bottom Gradient Vignettes (Blackmagic Cinema readability)
            VStack(spacing: 0) {
                LinearGradient(
                    colors: [Color.black.opacity(0.75), Color.black.opacity(0.0)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 76)

                Spacer()

                LinearGradient(
                    colors: [Color.black.opacity(0.0), Color.black.opacity(0.78)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 82)
            }
            .allowsHitTesting(false)

            // HUD Overlay Layers
            VStack(spacing: 0) {
                topBlackmagicBar
                    .padding(.horizontal, 14)
                    .padding(.top, 8)

                // Secondary Status Row (Thermal dot + LUT / EIS / GCSV badges)
                secondaryStatusStrip
                    .padding(.horizontal, 14)
                    .padding(.top, 4)

                // Floating Parameter Tray (when a top-bar or tool control is tapped)
                if let tray = activeTray {
                    floatingControlTray(for: tray)
                        .padding(.horizontal, 14)
                        .padding(.top, 6)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }

                Spacer(minLength: 4)

                // Banners (Error / Warning / Saved Toast)
                VStack(spacing: 4) {
                    if let error = appState.errorBanner {
                        bannerToast(text: error, tint: .red)
                    }
                    if let warning = appState.warningBanner {
                        bannerToast(text: warning, tint: .orange)
                    }
                    if let status = appState.statusBanner {
                        bannerToast(text: status, tint: Color(red: 0.12, green: 0.58, blue: 0.25))
                    }
                }
                .padding(.bottom, 6)

                // Bottom Blackmagic Strip (Scopes | Internal Storage Card | Audio VU Meter)
                bottomBlackmagicBar
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
            }
        }
    }

    // MARK: - Top Blackmagic Status Bar (Exact Layout from Screenshot)

    private var topBlackmagicBar: some View {
        HStack(alignment: .center, spacing: 10) {
            // Left group: LENS | FPS | SHUTTER | IRIS
            HStack(spacing: 12) {
                topParamButton(
                    label: "LENS",
                    value: appState.selectedLens.focalLengthLabel,
                    isSelected: activeTray == .lens,
                    isLocked: false
                ) { toggleTray(.lens) }
                .disabled(appState.isRecording)

                topParamButton(
                    label: "FPS",
                    value: formatFPSCompact(appState.targetFPS),
                    isSelected: activeTray == .fps,
                    isLocked: false
                ) { toggleTray(.fps) }
                .disabled(appState.isRecording)

                topParamButton(
                    label: "SHUTTER",
                    value: appState.formattedShutterReadout,
                    isSelected: activeTray == .shutter,
                    isLocked: appState.manualParams.isExposureManual || appState.manualParams.lock180ShutterAngle
                ) { toggleTray(.shutter) }

                VStack(alignment: .leading, spacing: 1) {
                    Text("IRIS")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundColor(.white.opacity(0.65))
                    Text(appState.selectedLens.apertureLabel)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundColor(.white.opacity(0.75))
                }
            }

            Spacer(minLength: 4)

            // Center Big Cinema Timecode (00:00:00:00)
            Text(appState.formattedTimecode)
                .font(.system(size: 22, weight: .regular, design: .monospaced))
                .foregroundColor(appState.isRecording ? .red : .white)
                .shadow(color: .black.opacity(0.8), radius: 2, x: 0, y: 1)

            Spacer(minLength: 4)

            // Right group: ISO | WB | TINT | OG/16:9 Badge | Battery
            HStack(spacing: 12) {
                topParamButton(
                    label: "ISO",
                    value: "\(Int((appState.manualParams.isExposureManual ? appState.manualParams.iso : appState.liveISO).rounded()))",
                    isSelected: activeTray == .iso,
                    isLocked: appState.manualParams.isExposureManual
                ) { toggleTray(.iso) }

                topParamButton(
                    label: "WB",
                    value: "\(Int((appState.manualParams.isWBManual ? appState.manualParams.wbKelvin : appState.liveWBKelvin).rounded()))K",
                    isSelected: activeTray == .wb,
                    isLocked: appState.manualParams.isWBManual
                ) { toggleTray(.wb) }

                topParamButton(
                    label: "TINT",
                    value: "\(Int((appState.manualParams.isWBManual ? appState.manualParams.wbTint : appState.liveWBTint).rounded()))",
                    isSelected: activeTray == .tint,
                    isLocked: appState.manualParams.isWBManual
                ) { toggleTray(.tint) }

                // Stacked Format / Aspect Pill (OG 4K / 4:3  or  4K / 16:9)
                Button {
                    toggleTray(.format)
                } label: {
                    VStack(spacing: 0) {
                        Text(appState.captureMode.badgeTop)
                            .font(.system(size: 9, weight: .heavy))
                            .foregroundColor(.black)
                            .frame(minWidth: 34)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1.5)
                            .background(activeTray == .format ? Color.blue : Color.white)
                        Text(appState.captureMode.badgeBottom)
                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                            .foregroundColor(.white)
                            .frame(minWidth: 34)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1.5)
                            .background(Color.black.opacity(0.75))
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .stroke(Color.white.opacity(0.45), lineWidth: 0.8)
                    )
                }
                .disabled(appState.isRecording)

                // Blackmagic Battery Indicator
                batteryIndicator
            }
        }
    }

    private func topParamButton(
        label: String,
        value: String,
        isSelected: Bool,
        isLocked: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 3) {
                    Text(label)
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundColor(isSelected ? .cyan : .white.opacity(0.68))
                    if isLocked {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 7, weight: .bold))
                            .foregroundColor(.white)
                            .padding(2)
                            .background(Color.blue)
                            .clipShape(RoundedRectangle(cornerRadius: 2))
                    }
                }
                Text(value)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(isSelected ? .cyan : .white)
                    .lineLimit(1)
            }
        }
        .buttonStyle(.plain)
    }

    private var batteryIndicator: some View {
        let pct = Int((appState.batteryLevel * 100).rounded())
        let isLow = appState.batteryLevel < 0.2
        return HStack(spacing: 1.5) {
            ZStack {
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(isLow ? Color.red.opacity(0.85) : Color.white)
                    .frame(width: 30, height: 15)
                Text("\(pct)%")
                    .font(.system(size: 8.5, weight: .heavy, design: .monospaced))
                    .foregroundColor(isLow ? .white : .black)
            }
            RoundedRectangle(cornerRadius: 1)
                .fill(Color.white.opacity(0.8))
                .frame(width: 2, height: 6)
        }
    }

    // MARK: - Secondary Status Row (Below Top Bar)

    private var secondaryStatusStrip: some View {
        HStack(spacing: 8) {
            // Thermal Indicator Dot
            Circle()
                .fill(appState.thermalLevel.color)
                .frame(width: 6, height: 6)

            // Active LUT Badge (matching screenshot's [LUT] badge under LENS)
            Button {
                appState.toggleLUTQuick()
            } label: {
                Text(appState.lutMode == .burnIn ? "LUT BURN" : "LUT")
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .foregroundColor(appState.lutMode != .off ? .black : .white.opacity(0.75))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(appState.lutMode != .off ? Color.white : Color.black.opacity(0.5))
                    .clipShape(RoundedRectangle(cornerRadius: 3))
                    .overlay(
                        RoundedRectangle(cornerRadius: 3)
                            .stroke(Color.white.opacity(0.55), lineWidth: 0.8)
                    )
            }

            // Custom Gyro-EIS Badge
            if appState.gyroEISLevel.isActive {
                Text("EIS \(appState.gyroEISLevel.shortBadge)")
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .foregroundColor(.black)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.cyan)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
            } else if appState.nativeISPStabilization != .off {
                Text("ISP \(appState.nativeISPStabilization.label.uppercased())")
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .foregroundColor(.black)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.green)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
            }

            // Gyroflow .gcsv Sidecar Badge
            if appState.isGCSVReady || appState.isGCSVRecordingActive {
                HStack(spacing: 3) {
                    Circle()
                        .fill(appState.isGCSVRecordingActive ? Color.red : Color.white)
                        .frame(width: 5, height: 5)
                    Text(appState.isGCSVRecordingActive ? "GCSV REC" : "GCSV READY")
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .foregroundColor(appState.isGCSVRecordingActive ? .red : .white)
                }
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Color.black.opacity(0.55))
                .clipShape(RoundedRectangle(cornerRadius: 3))
            }

            if appState.manualParams.slowShutterMode != .off {
                Text("SLOW \(appState.manualParams.slowShutterMode.shortLabel)")
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .foregroundColor(.black)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.orange)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
            }

            Spacer()

            // Codec & Bitrate micro-tag
            Text("\(appState.codec.shortLabel) • \(Int(appState.bitrateMbps))M • \(appState.activeOutputDimensions.width)×\(appState.activeOutputDimensions.height)")
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundColor(.white.opacity(0.68))

            if appState.droppedFrameCount > 0 {
                Text("DROP \(appState.droppedFrameCount)")
                    .font(.system(size: 9, weight: .heavy, design: .monospaced))
                    .foregroundColor(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Color.red)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
            }
        }
    }

    // MARK: - Bottom Blackmagic Strip (Scopes | Internal Storage | Stereo Audio VU Meter)

    private var bottomBlackmagicBar: some View {
        HStack(alignment: .bottom, spacing: 10) {
            // Bottom-Left: Histogram / Waveform / RGB Parade
            ScopesOverlayView(
                scopeType: appState.scopeType,
                data: appState.scopeData,
                profileLabel: appState.colorProfile.shortLabel
            ) {
                appState.scopeType = appState.scopeType.next
                appState.syncPipelineRenderConfig()
            }

            Spacer(minLength: 4)

            // Bottom-Center: Blackmagic Internal Storage Card
            internalStorageCard

            Spacer(minLength: 4)

            // Bottom-Right: Stereo L/R Audio VU Meter
            AudioMeterView(
                micName: appState.activeAudioInputName,
                levels: appState.audioMeterLevels
            ) {
                toggleTray(.audioQuick)
            }
        }
    }

    private var internalStorageCard: some View {
        Button {
            showMediaBrowser = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "iphone")
                    .font(.system(size: 24, weight: .light))
                    .foregroundColor(.white.opacity(0.85))

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("Internal Storage")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundColor(.white.opacity(0.8))
                        Text(appState.activeRecordingClipName ?? appState.nextClipFileName)
                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                            .foregroundColor(appState.isRecording ? .red : .white.opacity(0.55))
                    }

                    Text(AppState.formatStorageDuration(appState.storageSummary.remainingDuration))
                        .font(.system(size: 16, weight: .bold, design: .monospaced))
                        .foregroundColor(.white)

                    // Usage bar
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.white.opacity(0.22))
                            Capsule()
                                .fill(appState.storageSummary.usedFraction > 0.9 ? Color.red : Color.blue)
                                .frame(width: geo.size.width * CGFloat(appState.storageSummary.usedFraction))
                        }
                    }
                    .frame(width: 112, height: 3.5)

                    HStack {
                        Text("\(appState.storageSummary.usedPercentInt)%")
                        Spacer()
                        Text("\(appState.storageSummary.freeGBText) free")
                    }
                    .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.75))
                    .frame(width: 112)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.black.opacity(0.62))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color.white.opacity(0.14), lineWidth: 0.75)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Right Inner Tool Column (Blackmagic #0C1017 Vertical Rail)

    private var rightToolStrip: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 10)

            // 1. Frame Guides & Monitor Assist ([ ])
            railToolButton(
                systemImage: "viewfinder",
                isActive: activeTray == .assistGuides || appState.enableZebra || appState.enablePeaking || appState.enableFalseColor,
                badgeText: nil
            ) {
                toggleTray(.assistGuides)
            }

            Spacer(minLength: 6)

            // 2. Focus (Auto / Manual Focus Slider)
            railToolButton(
                systemImage: "camera.metering.center.weighted",
                isActive: activeTray == .focus || appState.manualParams.isFocusManual,
                badgeText: appState.manualParams.isFocusManual ? "M" : "A"
            ) {
                toggleTray(.focus)
            }

            Spacer(minLength: 6)

            // 3. Exposure / Slow Shutter (+/-)
            railToolButton(
                systemImage: "plusminus.circle",
                isActive: activeTray == .exposureSlow || appState.manualParams.slowShutterMode != .off,
                badgeText: nil
            ) {
                toggleTray(.exposureSlow)
            }

            Spacer(minLength: 10)

            // 4. BIG Record Trigger (Exact Blackmagic Ring + Deep Red Circle)
            Button {
                appState.toggleRecording()
            } label: {
                ZStack {
                    Circle()
                        .stroke(Color.white, lineWidth: 2.5)
                        .frame(width: 48, height: 48)

                    if appState.isRecording {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.red)
                            .frame(width: 20, height: 20)
                    } else {
                        Circle()
                            .fill(Color(red: 0.72, green: 0.08, blue: 0.06))
                            .frame(width: 34, height: 34)
                    }
                }
            }
            .disabled(!appState.isSessionRunning || appState.isConfiguringCamera)

            Spacer(minLength: 10)

            // 5. AE / AF / WB Lock
            railToolButton(
                systemImage: appState.isAEAFWBLocked ? "lock.circle.fill" : "record.circle",
                isActive: appState.isAEAFWBLocked,
                badgeText: nil
            ) {
                appState.toggleAEAFWBLock()
            }

            Spacer(minLength: 6)

            // 6. Quick LUT Toggle
            Button {
                appState.toggleLUTQuick()
            } label: {
                VStack(spacing: 3) {
                    Text("LUT")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(appState.lutMode != .off ? .black : .white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(appState.lutMode != .off ? Color.white : Color.clear)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .overlay(
                            RoundedRectangle(cornerRadius: 4)
                                .stroke(Color.white.opacity(0.8), lineWidth: 1.1)
                        )
                    Circle()
                        .fill(appState.lutMode != .off ? Color.white : Color.clear)
                        .frame(width: 4, height: 4)
                }
            }
            .buttonStyle(.plain)

            Spacer(minLength: 6)

            // 7. Quick Gyro-EIS Cycle
            railToolButton(
                systemImage: "gyroscope",
                isActive: appState.gyroEISLevel.isActive,
                badgeText: appState.gyroEISLevel.isActive ? appState.gyroEISLevel.shortBadge : nil
            ) {
                appState.cycleGyroEIS()
            }

            Spacer(minLength: 10)
        }
        .frame(width: 58)
        .background(Color(red: 0.05, green: 0.065, blue: 0.095))
    }

    private func railToolButton(
        systemImage: String,
        isActive: Bool,
        badgeText: String?,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: systemImage)
                    .font(.system(size: 20, weight: .light))
                    .foregroundColor(isActive ? .cyan : .white.opacity(0.9))
                    .frame(width: 40, height: 34)

                if let badge = badgeText {
                    Text(badge)
                        .font(.system(size: 8.5, weight: .heavy, design: .monospaced))
                        .foregroundColor(isActive ? .cyan : .white)
                        .offset(x: 2, y: 1)
                }
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: - Far-Right Blackmagic Navigation Sidebar

    private var rightNavigationSidebar: some View {
        VStack(spacing: 8) {
            Spacer()

            sidebarNavButton(title: "Camera", icon: "video", isSelected: true) {
                activeTray = nil
            }

            sidebarNavButton(title: "Media", icon: "play.rectangle", isSelected: false) {
                showMediaBrowser = true
            }

            sidebarNavButton(title: "Gyro", icon: "gyroscope", isSelected: false) {
                presentedSettingsTab = .stabilization
            }

            sidebarNavButton(title: "Settings", icon: "gearshape", isSelected: false) {
                presentedSettingsTab = .recordFormat
            }

            Spacer()
        }
        .padding(.horizontal, 4)
        .frame(width: 62)
        .background(Color(red: 0.025, green: 0.03, blue: 0.045))
    }

    private func sidebarNavButton(
        title: String,
        icon: String,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 19, weight: .light))
                Text(title)
                    .font(.system(size: 9.5, weight: .medium))
            }
            .foregroundColor(isSelected ? Color(red: 0.25, green: 0.58, blue: 1.0) : .white.opacity(0.82))
            .frame(width: 52, height: 54)
            .background(
                isSelected
                    ? Color(red: 0.07, green: 0.14, blue: 0.24)
                    : Color.clear
            )
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Interactive Floating Parameter Trays

    @ViewBuilder
    private func floatingControlTray(for tray: ActiveHUDTray) -> some View {
        HStack(spacing: 10) {
            switch tray {
            case .lens:
                ForEach(appState.availableLenses) { lens in
                    trayChip(
                        title: "\(lens.focalLengthLabel) (\(lens.label))",
                        isSelected: appState.selectedLens == lens
                    ) {
                        appState.selectLens(lens)
                    }
                }

            case .fps:
                ForEach(appState.supportedFPSPresets, id: \.self) { fps in
                    trayChip(
                        title: "\(formatFPSCompact(fps)) fps",
                        isSelected: abs(appState.targetFPS - fps) < 0.1
                    ) {
                        appState.selectFPS(fps)
                    }
                }

            case .format:
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(CaptureMode.allCases) { mode in
                            trayChip(
                                title: mode.shortLabel,
                                isSelected: appState.captureMode == mode
                            ) {
                                appState.selectCaptureMode(mode)
                            }
                        }
                    }
                }

            case .shutter:
                trayChip(
                    title: appState.manualParams.isExposureManual ? "MANUAL" : "AUTO",
                    isSelected: appState.manualParams.isExposureManual
                ) { appState.toggleExposureManual() }

                trayChip(
                    title: "180° LOCK",
                    isSelected: appState.manualParams.lock180ShutterAngle
                ) { appState.toggleShutter180Lock() }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach([24, 30, 48, 50, 60, 100, 120, 250, 500, 1000], id: \.self) { denom in
                            let sec = 1.0 / Double(denom)
                            let isCurrent = appState.manualParams.isExposureManual &&
                                abs(appState.manualParams.shutterSeconds - sec) < (sec * 0.12)
                            trayChip(title: "1/\(denom)", isSelected: isCurrent) {
                                appState.updateManualParams { p in
                                    p.isExposureManual = true
                                    p.lock180ShutterAngle = false
                                    p.slowShutterMode = .off
                                    p.shutterSeconds = sec
                                }
                            }
                        }
                    }
                }

            case .iso:
                trayChip(
                    title: appState.manualParams.isExposureManual ? "MANUAL" : "AUTO",
                    isSelected: appState.manualParams.isExposureManual
                ) { appState.toggleExposureManual() }

                Slider(
                    value: Binding(
                        get: {
                            Double(appState.manualParams.isExposureManual ? appState.manualParams.iso : appState.liveISO)
                        },
                        set: { val in
                            appState.updateManualParams { p in
                                p.isExposureManual = true
                                p.iso = Float(val)
                            }
                        }
                    ),
                    in: Double(appState.deviceBounds.minISO)...Double(appState.deviceBounds.maxISO)
                )
                .tint(.orange)
                .frame(maxWidth: 220)

                Text("ISO \(Int((appState.manualParams.isExposureManual ? appState.manualParams.iso : appState.liveISO).rounded()))")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundColor(.orange)

            case .wb:
                trayChip(
                    title: appState.manualParams.isWBManual ? "MANUAL" : "AWB",
                    isSelected: appState.manualParams.isWBManual
                ) { appState.toggleWBManual() }

                ForEach([3200, 4500, 5600, 6500], id: \.self) { k in
                    trayChip(
                        title: "\(k)K",
                        isSelected: appState.manualParams.isWBManual && abs(appState.manualParams.wbKelvin - Float(k)) < 150
                    ) {
                        appState.updateManualParams { p in
                            p.isWBManual = true
                            p.wbKelvin = Float(k)
                        }
                    }
                }

                Slider(
                    value: Binding(
                        get: { Double(appState.manualParams.isWBManual ? appState.manualParams.wbKelvin : appState.liveWBKelvin) },
                        set: { val in
                            appState.updateManualParams { p in
                                p.isWBManual = true
                                p.wbKelvin = Float(val)
                            }
                        }
                    ),
                    in: 2000...10000,
                    step: 50
                )
                .tint(.orange)
                .frame(maxWidth: 160)

            case .tint:
                trayChip(
                    title: appState.manualParams.isWBManual ? "MANUAL" : "AWB",
                    isSelected: appState.manualParams.isWBManual
                ) { appState.toggleWBManual() }

                Slider(
                    value: Binding(
                        get: { Double(appState.manualParams.isWBManual ? appState.manualParams.wbTint : appState.liveWBTint) },
                        set: { val in
                            appState.updateManualParams { p in
                                p.isWBManual = true
                                p.wbTint = Float(val)
                            }
                        }
                    ),
                    in: -150...150,
                    step: 1
                )
                .tint(.green)
                .frame(maxWidth: 220)

                Text(String(format: "%+.0f", appState.manualParams.isWBManual ? appState.manualParams.wbTint : appState.liveWBTint))
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundColor(.white)

            case .focus:
                trayChip(
                    title: appState.manualParams.isFocusManual ? "MF" : "AF",
                    isSelected: appState.manualParams.isFocusManual
                ) { appState.toggleFocusManual() }

                if appState.deviceBounds.supportsManualFocus {
                    Slider(
                        value: Binding(
                            get: { Double(appState.manualParams.isFocusManual ? appState.manualParams.focusLensPosition : appState.liveFocusPosition) },
                            set: { val in
                                appState.updateManualParams { p in
                                    p.isFocusManual = true
                                    p.focusLensPosition = Float(val)
                                }
                            }
                        ),
                        in: 0.0...1.0
                    )
                    .tint(.cyan)
                    .frame(maxWidth: 210)

                    Text(String(format: "%.2f", appState.manualParams.isFocusManual ? appState.manualParams.focusLensPosition : appState.liveFocusPosition))
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundColor(.cyan)
                } else {
                    Text("0.5x Ultra Wide = Fixed Focus")
                        .font(.caption)
                        .foregroundColor(.orange)
                }

                trayChip(title: "PEAK", isSelected: appState.enablePeaking) {
                    appState.enablePeaking.toggle()
                    appState.syncPipelineRenderConfig()
                }

            case .exposureSlow:
                ForEach(SlowShutterMode.allCases) { mode in
                    trayChip(
                        title: mode == .off ? "Normal" : mode.shortLabel,
                        isSelected: appState.manualParams.slowShutterMode == mode
                    ) {
                        appState.updateManualParams { $0.slowShutterMode = mode }
                    }
                }

                if appState.manualParams.slowShutterMode == .nativeStepPrint {
                    Slider(
                        value: Binding(
                            get: { appState.manualParams.stepPrintFPS },
                            set: { val in appState.updateManualParams { $0.stepPrintFPS = val } }
                        ),
                        in: max(2.0, appState.deviceBounds.minFrameRate)...15.0,
                        step: 1.0
                    )
                    .tint(.orange)
                    .frame(maxWidth: 140)
                    Text("1/\(Int(appState.manualParams.stepPrintFPS))s")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundColor(.orange)
                } else if appState.manualParams.slowShutterMode == .temporalBlend {
                    Slider(
                        value: Binding(
                            get: { Double(appState.manualParams.temporalBlendFrames) },
                            set: { val in appState.updateManualParams { $0.temporalBlendFrames = Int(val) } }
                        ),
                        in: 2...12,
                        step: 1
                    )
                    .tint(.orange)
                    .frame(maxWidth: 140)
                    Text("N=\(appState.manualParams.temporalBlendFrames)")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundColor(.orange)
                } else if !appState.manualParams.isExposureManual {
                    Text("EV")
                        .font(.caption.bold())
                        .foregroundColor(.white.opacity(0.75))
                    Slider(
                        value: Binding(
                            get: { Double(appState.manualParams.exposureBiasEV) },
                            set: { val in appState.updateManualParams { $0.exposureBiasEV = Float(val) } }
                        ),
                        in: -2.0...2.0,
                        step: 0.25
                    )
                    .tint(.white)
                    .frame(maxWidth: 140)
                    Text(String(format: "%+.1f", appState.manualParams.exposureBiasEV))
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundColor(.white)
                }

            case .assistGuides:
                trayChip(title: "ZEBRA", isSelected: appState.enableZebra) {
                    appState.enableZebra.toggle()
                    appState.syncPipelineRenderConfig()
                }
                trayChip(title: "PEAK", isSelected: appState.enablePeaking) {
                    appState.enablePeaking.toggle()
                    appState.syncPipelineRenderConfig()
                }
                trayChip(title: "FALSE", isSelected: appState.enableFalseColor) {
                    appState.enableFalseColor.toggle()
                    appState.syncPipelineRenderConfig()
                }
                Divider().frame(height: 18).background(Color.white.opacity(0.25))
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(FrameGuideOption.allCases) { g in
                            trayChip(title: g.shortLabel, isSelected: appState.frameGuide == g) {
                                appState.frameGuide = g
                            }
                        }
                    }
                }

            case .audioQuick:
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(appState.audioInputs) { input in
                            trayChip(
                                title: input.name,
                                isSelected: appState.activeAudioInputName.localizedCaseInsensitiveContains(input.name)
                            ) {
                                appState.selectAudioInput(uid: input.id)
                            }
                        }
                    }
                }
            }

            Button {
                withAnimation(.easeOut(duration: 0.15)) { activeTray = nil }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(.white.opacity(0.65))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(red: 0.07, green: 0.08, blue: 0.11).opacity(0.92))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.white.opacity(0.18), lineWidth: 0.8)
        )
    }

    private func trayChip(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundColor(isSelected ? .black : .white)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(isSelected ? Color.orange : Color.white.opacity(0.14))
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func toggleTray(_ tray: ActiveHUDTray) {
        withAnimation(.easeOut(duration: 0.16)) {
            activeTray = (activeTray == tray) ? nil : tray
        }
    }

    private func bannerToast(text: String, tint: Color) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold, design: .monospaced))
            .foregroundColor(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(tint.opacity(0.88))
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private var permissionDeniedOverlay: some View {
        VStack(spacing: 14) {
            Image(systemName: "camera.fill")
                .font(.system(size: 36))
                .foregroundColor(.orange)
            Text("Izin Kamera Diperlukan")
                .font(.headline)
                .foregroundColor(.white)
            Text("Aktifkan akses Kamera & Mikrofon di Settings iOS untuk menggunakan OpenGateCam.")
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
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private func formatFPSCompact(_ fps: Double) -> String {
        if abs(fps.rounded() - fps) < 0.05 {
            return "\(Int(fps.rounded()))"
        }
        return String(format: "%.2f", fps)
    }
}
