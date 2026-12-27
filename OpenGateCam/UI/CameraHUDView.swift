import SwiftUI
import UIKit

// MARK: - Interactive Floating HUD Drawer Identifiers

private enum ActiveHUDTray: Equatable {
    case lensReal
    case digitalZoom
    case fps
    case shutter
    case iso
    case wbTint
    case format
    case focus
    case exposureEV
    case assistGuides
    case audioQuick
}

// MARK: - Blackmagic Camera-Inspired Landscape HUD (Zero Truncation on 5.8" iPhone 11 Pro)

struct CameraHUDView: View {
    @ObservedObject var appState: AppState

    @State private var activeTray: ActiveHUDTray?
    @State private var presentedSettingsTab: SettingsTab?
    @State private var showMediaBrowser = false

    private let unifiedShutterDenominators: [Int] = [
        4, 6, 8, 12, 15, 24, 25, 30, 48, 50, 60, 100, 120, 250, 500, 1000, 2000, 4000, 8000
    ]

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
                    viewfinderPane
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    rightToolStrip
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
            GeometryReader { geo in
                MetalPreviewView(
                    pipeline: appState.metalPipeline,
                    resolution: appState.viewfinderResolution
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

            FrameGuidesOverlayView(
                guide: appState.frameGuide,
                sourceAspectRatio: sourceAspectRatio
            )

            VStack(spacing: 0) {
                LinearGradient(
                    colors: [Color.black.opacity(0.78), Color.black.opacity(0.0)],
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

            VStack(spacing: 0) {
                topBlackmagicBar
                    .padding(.horizontal, 8)
                    .padding(.top, 6)

                secondaryStatusStrip
                    .padding(.horizontal, 8)
                    .padding(.top, 4)

                if let tray = activeTray {
                    floatingControlTray(for: tray)
                        .padding(.horizontal, 8)
                        .padding(.top, 6)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }

                Spacer(minLength: 4)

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

                bottomBlackmagicBar
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
            }
        }
    }

    // MARK: - Top Blackmagic Status Bar (Compact, Zero-Truncation Fit for 5.8" iPhone 11 Pro)

    private var topBlackmagicBar: some View {
        HStack(alignment: .center, spacing: 6) {
            // Left group: REAL LENS | FPS | SHUTTER | IRIS
            HStack(spacing: 8) {
                topParamButton(
                    label: appState.selectedLens.isFront ? "FRONT" : "LENS",
                    value: appState.selectedLens.focalLengthLabel,
                    isSelected: activeTray == .lensReal,
                    isLocked: false
                ) { toggleTray(.lensReal) }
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

                VStack(alignment: .leading, spacing: 0.5) {
                    Text("IRIS")
                        .font(.system(size: 7.5, weight: .semibold))
                        .foregroundColor(.white.opacity(0.62))
                    Text(appState.selectedLens.apertureLabel)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.white.opacity(0.75))
                }
                .fixedSize(horizontal: true, vertical: false)
            }

            Spacer(minLength: 2)

            // Center Cinema Timecode (00:00:00:00)
            Text(appState.formattedTimecode)
                .font(.system(size: 17, weight: .semibold, design: .monospaced))
                .foregroundColor(appState.isRecording ? .red : .white)
                .fixedSize(horizontal: true, vertical: false)
                .shadow(color: .black.opacity(0.85), radius: 2, x: 0, y: 1)

            Spacer(minLength: 2)

            // Right group: ISO | WB | TINT | Format Badge | Battery
            HStack(spacing: 8) {
                topParamButton(
                    label: "ISO",
                    value: "\(Int((appState.manualParams.isExposureManual ? appState.manualParams.iso : appState.liveISO).rounded()))",
                    isSelected: activeTray == .iso,
                    isLocked: appState.manualParams.isExposureManual || appState.isExposureLockedForRecord
                ) { toggleTray(.iso) }

                topParamButton(
                    label: "WB",
                    value: "\(Int((appState.manualParams.isWBManual ? appState.manualParams.wbKelvin : appState.liveWBKelvin).rounded()))K",
                    isSelected: activeTray == .wbTint,
                    isLocked: appState.manualParams.isWBManual || appState.isAWBLockedForRecord
                ) { toggleTray(.wbTint) }

                topParamButton(
                    label: "TINT",
                    value: "\(Int((appState.manualParams.isWBManual ? appState.manualParams.wbTint : appState.liveWBTint).rounded()))",
                    isSelected: activeTray == .wbTint,
                    isLocked: false
                ) { toggleTray(.wbTint) }

                // Format / Aspect Badge (OG 3K 4:3 or 4K 16:9)
                Button {
                    toggleTray(.format)
                } label: {
                    VStack(spacing: 0) {
                        Text(appState.captureMode.badgeTop)
                            .font(.system(size: 8.5, weight: .heavy))
                            .foregroundColor(.black)
                            .frame(minWidth: 32)
                            .padding(.horizontal, 3.5)
                            .padding(.vertical, 1)
                            .background(activeTray == .format ? Color.blue : Color.white)
                        Text(appState.captureMode.badgeBottom)
                            .font(.system(size: 8, weight: .bold, design: .monospaced))
                            .foregroundColor(.white)
                            .frame(minWidth: 32)
                            .padding(.horizontal, 3.5)
                            .padding(.vertical, 1)
                            .background(Color.black.opacity(0.75))
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .stroke(Color.white.opacity(0.45), lineWidth: 0.8)
                    )
                }
                .fixedSize(horizontal: true, vertical: false)
                .disabled(appState.isRecording)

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
            VStack(alignment: .leading, spacing: 0.5) {
                HStack(spacing: 2) {
                    Text(label)
                        .font(.system(size: 7.5, weight: .semibold))
                        .foregroundColor(isSelected ? .cyan : .white.opacity(0.68))
                        .lineLimit(1)
                    if isLocked {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 6.5, weight: .bold))
                            .foregroundColor(.white)
                            .padding(1.5)
                            .background(Color.blue)
                            .clipShape(RoundedRectangle(cornerRadius: 2))
                    }
                }
                Text(value)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(isSelected ? .cyan : .white)
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var batteryIndicator: some View {
        let pct = Int((appState.batteryLevel * 100).rounded())
        let isLow = appState.batteryLevel < 0.2
        return HStack(spacing: 1) {
            ZStack {
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(isLow ? Color.red.opacity(0.88) : Color.white)
                    .frame(width: 28, height: 14)
                Text("\(pct)%")
                    .font(.system(size: 8, weight: .heavy, design: .monospaced))
                    .foregroundColor(isLow ? .white : .black)
            }
            RoundedRectangle(cornerRadius: 1)
                .fill(Color.white.opacity(0.8))
                .frame(width: 2, height: 5)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    // MARK: - Secondary Status Row (Thermal Badge + LUT + GDA + EIS + CAMM/GCSV + Codec)

    private var secondaryStatusStrip: some View {
        HStack(spacing: 6) {
            // Visible Thermal Temperature State Badge
            HStack(spacing: 3) {
                Image(systemName: appState.thermalLevel.icon)
                    .font(.system(size: 9, weight: .bold))
                Text(appState.thermalLevel.rawValue)
                    .font(.system(size: 8, weight: .heavy, design: .monospaced))
            }
            .foregroundColor(appState.thermalLevel.color)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(Color.black.opacity(0.6))
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .overlay(
                RoundedRectangle(cornerRadius: 3)
                    .stroke(appState.thermalLevel.color.opacity(0.55), lineWidth: 0.7)
            )

            // LUT Badge
            Button {
                appState.toggleLUTQuick()
            } label: {
                Text(appState.lutMode == .burnIn ? "LUT BURN" : "LUT")
                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                    .foregroundColor(appState.lutMode != .off ? .black : .white.opacity(0.75))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(appState.lutMode != .off ? Color.white : Color.black.opacity(0.5))
                    .clipShape(RoundedRectangle(cornerRadius: 3))
                    .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.white.opacity(0.5), lineWidth: 0.7))
            }

            // Gamma Display Assist Badge (tap to toggle Log vs Rec.709 Assist!)
            if appState.colorProfile.usesSoftwareLog && (appState.lutMode == .off || appState.activeLUT == nil) {
                Button {
                    appState.enableGammaAssist.toggle()
                    appState.syncPipelineRenderConfig()
                } label: {
                    Text(appState.enableGammaAssist ? "GDA 709" : "RAW LOG")
                        .font(.system(size: 8, weight: .bold, design: .monospaced))
                        .foregroundColor(appState.enableGammaAssist ? .black : .white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(appState.enableGammaAssist ? Color.yellow : Color.black.opacity(0.55))
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                }
            }

            // Live Gyro-EIS or Native ISP Badge
            if appState.gyroEISLevel.isActive {
                Text("EIS \(appState.gyroEISLevel.shortBadge)")
                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                    .foregroundColor(.black)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.cyan)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
            } else if appState.nativeISPStabilization != .off {
                Text("ISP \(appState.nativeISPStabilization.label.uppercased())")
                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                    .foregroundColor(.black)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.green)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
            }

            // Sidecar .gcsv Gyroflow Status Badge
            if appState.isGCSVReady || appState.isGCSVRecordingActive {
                HStack(spacing: 3) {
                    Circle()
                        .fill(appState.isGCSVRecordingActive ? Color.red : Color.white)
                        .frame(width: 5, height: 5)
                    Text(appState.isGCSVRecordingActive ? "GCSV REC" : "GCSV READY")
                        .font(.system(size: 8, weight: .bold, design: .monospaced))
                        .foregroundColor(appState.isGCSVRecordingActive ? .red : .white)
                }
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Color.black.opacity(0.55))
                .clipShape(RoundedRectangle(cornerRadius: 3))
            }

            if appState.isSlowShutterCurrentlyActive {
                Text("SLOW \(appState.manualParams.slowShutterBackend.shortLabel)")
                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                    .foregroundColor(.black)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.orange)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
            }

            Spacer()

            // Dedicated Digital Zoom Button (separate from top-left Real Lens!)
            Button {
                toggleTray(.digitalZoom)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "plus.magnifyingglass")
                        .font(.system(size: 8.5, weight: .bold))
                    Text(appState.isDigitalZoomActive ? "ZOOM \(appState.effectiveFocalLengthLabel)" : "ZOOM 1x")
                        .font(.system(size: 8.5, weight: .heavy, design: .monospaced))
                }
                .foregroundColor(appState.isDigitalZoomActive || activeTray == .digitalZoom ? .black : .white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2.5)
                .background(appState.isDigitalZoomActive || activeTray == .digitalZoom ? Color.orange : Color.black.opacity(0.6))
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(Color.white.opacity(0.35), lineWidth: 0.7)
                )
            }
            .buttonStyle(.plain)

            Text("\(appState.codec.shortLabel) • \(Int(appState.bitrateMbps))M • \(appState.viewfinderResolution.shortLabel)")
                .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                .foregroundColor(.white.opacity(0.65))
                .lineLimit(1)

            if appState.droppedFrameCount > 0 {
                Text("DROP \(appState.droppedFrameCount)")
                    .font(.system(size: 8.5, weight: .heavy, design: .monospaced))
                    .foregroundColor(.white)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1.5)
                    .background(Color.red)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
            }
        }
    }

    // MARK: - Bottom Blackmagic Strip

    private var bottomBlackmagicBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            ScopesOverlayView(
                scopeType: appState.scopeType,
                data: appState.scopeData,
                profileLabel: appState.isGammaAssistCurrentlyActive
                    ? "\(appState.colorProfile.shortLabel) (709)"
                    : appState.colorProfile.shortLabel
            ) {
                appState.scopeType = appState.scopeType.next
                appState.syncPipelineRenderConfig()
            }

            Spacer(minLength: 4)

            internalStorageCard

            Spacer(minLength: 4)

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
            HStack(spacing: 9) {
                Image(systemName: "iphone")
                    .font(.system(size: 22, weight: .light))
                    .foregroundColor(.white.opacity(0.85))

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text("Internal Storage")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(.white.opacity(0.8))
                        Text(appState.activeRecordingClipName ?? appState.nextClipFileName)
                            .font(.system(size: 8, weight: .bold, design: .monospaced))
                            .foregroundColor(appState.isRecording ? .red : .white.opacity(0.55))
                    }

                    Text(AppState.formatStorageDuration(appState.storageSummary.remainingDuration))
                        .font(.system(size: 15, weight: .bold, design: .monospaced))
                        .foregroundColor(.white)

                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.22))
                            Capsule()
                                .fill(appState.storageSummary.usedFraction > 0.9 ? Color.red : Color.blue)
                                .frame(width: geo.size.width * CGFloat(appState.storageSummary.usedFraction))
                        }
                    }
                    .frame(width: 108, height: 3.5)

                    HStack {
                        Text("\(appState.storageSummary.usedPercentInt)%")
                        Spacer()
                        Text("\(appState.storageSummary.freeGBText) free")
                    }
                    .font(.system(size: 8, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.75))
                    .frame(width: 108)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Color.black.opacity(0.62))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 0.75))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Right Inner Tool Column

    private var rightToolStrip: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 8)

            railToolButton(
                systemImage: "viewfinder",
                isActive: activeTray == .assistGuides || appState.enableZebra || appState.enablePeaking || appState.enableFalseColor,
                badgeText: nil
            ) { toggleTray(.assistGuides) }

            Spacer(minLength: 5)

            railToolButton(
                systemImage: "camera.metering.center.weighted",
                isActive: activeTray == .focus || appState.manualParams.isFocusManual,
                badgeText: appState.manualParams.isFocusManual ? "M" : "A"
            ) { toggleTray(.focus) }

            Spacer(minLength: 5)

            railToolButton(
                systemImage: "plusminus.circle",
                isActive: activeTray == .exposureEV,
                badgeText: nil
            ) { toggleTray(.exposureEV) }

            Spacer(minLength: 8)

            // BIG Blackmagic Record Trigger
            Button {
                appState.toggleRecording()
            } label: {
                ZStack {
                    Circle()
                        .stroke(Color.white, lineWidth: 2.5)
                        .frame(width: 46, height: 46)

                    if appState.isRecording {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.red)
                            .frame(width: 19, height: 19)
                    } else {
                        Circle()
                            .fill(Color(red: 0.72, green: 0.08, blue: 0.06))
                            .frame(width: 33, height: 33)
                    }
                }
            }
            .disabled(!appState.isSessionRunning || appState.isConfiguringCamera)

            Spacer(minLength: 8)

            // Flip Front / Back Camera Quick Button
            railToolButton(
                systemImage: "arrow.triangle.2.circlepath.camera",
                isActive: appState.selectedLens.isFront,
                badgeText: appState.selectedLens.isFront ? "F" : nil
            ) { appState.toggleFrontBackCamera() }
            .disabled(appState.isRecording)

            Spacer(minLength: 5)

            // Quick LUT Toggle
            Button {
                appState.toggleLUTQuick()
            } label: {
                VStack(spacing: 3) {
                    Text("LUT")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundColor(appState.lutMode != .off ? .black : .white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2.5)
                        .background(appState.lutMode != .off ? Color.white : Color.clear)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.white.opacity(0.8), lineWidth: 1))
                    Circle()
                        .fill(appState.lutMode != .off ? Color.white : Color.clear)
                        .frame(width: 4, height: 4)
                }
            }
            .buttonStyle(.plain)

            Spacer(minLength: 5)

            // Quick Adaptive Gyro-EIS Cycle
            railToolButton(
                systemImage: "gyroscope",
                isActive: appState.gyroEISLevel.isActive,
                badgeText: appState.gyroEISLevel.isActive ? appState.gyroEISLevel.shortBadge : nil
            ) { appState.cycleGyroEIS() }

            Spacer(minLength: 8)
        }
        .frame(width: 56)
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
                    .font(.system(size: 19, weight: .light))
                    .foregroundColor(isActive ? .cyan : .white.opacity(0.9))
                    .frame(width: 38, height: 32)

                if let badge = badgeText {
                    Text(badge)
                        .font(.system(size: 8, weight: .heavy, design: .monospaced))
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
            sidebarNavButton(title: "Camera", icon: "video", isSelected: true) { activeTray = nil }
            sidebarNavButton(title: "Media", icon: "play.rectangle", isSelected: false) { showMediaBrowser = true }
            sidebarNavButton(title: "Gyro", icon: "gyroscope", isSelected: false) { presentedSettingsTab = .stabilization }
            sidebarNavButton(title: "Settings", icon: "gearshape", isSelected: false) { presentedSettingsTab = .recordFormat }
            Spacer()
        }
        .padding(.horizontal, 4)
        .frame(width: 60)
        .background(Color(red: 0.025, green: 0.03, blue: 0.045))
    }

    private func sidebarNavButton(title: String, icon: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 18, weight: .light))
                Text(title).font(.system(size: 9, weight: .medium))
            }
            .foregroundColor(isSelected ? Color(red: 0.25, green: 0.58, blue: 1.0) : .white.opacity(0.82))
            .frame(width: 50, height: 52)
            .background(isSelected ? Color(red: 0.07, green: 0.14, blue: 0.24) : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Interactive Floating Parameter Trays

    @ViewBuilder
    private func floatingControlTray(for tray: ActiveHUDTray) -> some View {
        VStack(spacing: 6) {
            switch tray {
            case .lensReal:
                // Real Physical Lenses ONLY (13mm 0.5x / 26mm 1x / 52mm 2x / Front 23mm)
                HStack(spacing: 6) {
                    ForEach(appState.availableLenses) { lens in
                        trayChip(
                            title: lens.isFront ? "FRONT (\(lens.focalLengthLabel))" : "\(lens.focalLengthLabel) (\(lens.label))",
                            isSelected: appState.selectedLens == lens
                        ) {
                            appState.selectLens(lens)
                        }
                    }
                    Spacer(minLength: 4)
                    closeTrayButton
                }

            case .digitalZoom:
                // Dedicated Pure Digital Zoom Tray (1x Native, 35mm, 50mm, 85mm + smooth mm slider)
                HStack(spacing: 6) {
                    trayChip(
                        title: "1x (\(appState.selectedLens.focalLengthLabel))",
                        isSelected: !appState.isDigitalZoomActive
                    ) {
                        appState.resetDigitalZoomToNative()
                    }

                    ForEach([FocalLengthPreset.mm35, .mm50, .mm85]) { preset in
                        let enabled = preset.focalMM >= appState.selectedLens.nativeFocalLengthMM - 0.5
                        let selected = appState.isDigitalZoomActive && abs(appState.targetFocalLengthMM - preset.focalMM) <= 2.0
                        trayChip(title: preset.label, isSelected: selected) {
                            appState.selectDigitalZoomPreset(preset)
                        }
                        .opacity(enabled ? 1.0 : 0.35)
                        .disabled(!enabled)
                    }

                    Spacer(minLength: 4)
                    closeTrayButton
                }

                HStack(spacing: 8) {
                    Text("DIGITAL")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.65))
                    Slider(
                        value: Binding(
                            get: { appState.targetFocalLengthMM },
                            set: { appState.setFocalLengthMM($0) }
                        ),
                        in: appState.selectedLens.nativeFocalLengthMM...(appState.selectedLens.nativeFocalLengthMM * 4.0),
                        step: 1.0
                    )
                    .tint(.orange)
                    Text("\(Int(appState.targetFocalLengthMM.rounded()))mm (\(String(format: "%.1fx", appState.currentDigitalZoomFactor)))")
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .foregroundColor(.orange)
                        .frame(minWidth: 74, alignment: .trailing)
                }

            case .fps:
                HStack(spacing: 6) {
                    ForEach(appState.supportedFPSPresets, id: \.self) { fps in
                        trayChip(
                            title: "\(formatFPSCompact(fps)) fps",
                            isSelected: abs(appState.targetFPS - fps) < 0.1
                        ) { appState.selectFPS(fps) }
                    }
                    Spacer(minLength: 4)
                    closeTrayButton
                }

            case .format:
                HStack(spacing: 6) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(CaptureMode.allCases) { mode in
                                trayChip(title: mode.shortLabel, isSelected: appState.captureMode == mode) {
                                    appState.selectCaptureMode(mode)
                                }
                            }
                        }
                    }
                    closeTrayButton
                }

            case .shutter:
                // Unified Manual Shutter (1/4 Slow Shutter -> 1/8000 Max) + 180° Lock
                HStack(spacing: 6) {
                    trayChip(
                        title: appState.manualParams.isExposureManual ? "MANUAL" : "AUTO",
                        isSelected: appState.manualParams.isExposureManual
                    ) { appState.toggleExposureManual() }

                    trayChip(
                        title: "180°",
                        isSelected: appState.manualParams.lock180ShutterAngle
                    ) { appState.toggleShutter180Lock() }

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 5) {
                            ForEach(unifiedShutterDenominators, id: \.self) { denom in
                                let sec = 1.0 / Double(denom)
                                let isSlow = sec > (1.0 / max(appState.targetFPS, 1.0)) + 0.002
                                let isCurrent = appState.manualParams.isExposureManual &&
                                    !appState.manualParams.lock180ShutterAngle &&
                                    abs(appState.manualParams.shutterSeconds - sec) < (sec * 0.12)
                                Button {
                                    appState.updateExposure { p in
                                        p.isExposureManual = true
                                        p.lock180ShutterAngle = false
                                        p.shutterSeconds = sec
                                    }
                                } label: {
                                    Text("1/\(denom)")
                                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                        .foregroundColor(isCurrent ? .black : (isSlow ? .orange : .white))
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 5)
                                        .background(isCurrent ? Color.orange : Color.white.opacity(0.13))
                                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    closeTrayButton
                }

            case .iso:
                HStack(spacing: 6) {
                    trayChip(
                        title: appState.manualParams.isExposureManual ? "MANUAL" : "AUTO",
                        isSelected: appState.manualParams.isExposureManual
                    ) { appState.toggleExposureManual() }

                    trayChip(
                        title: appState.isoAutoLockOnRecord ? "REC LOCK ON" : "REC LOCK OFF",
                        isSelected: appState.isoAutoLockOnRecord
                    ) { appState.isoAutoLockOnRecord.toggle() }

                    Slider(
                        value: Binding(
                            get: { Double(appState.manualParams.isExposureManual ? appState.manualParams.iso : appState.liveISO) },
                            set: { val in
                                appState.updateExposure { p in
                                    p.isExposureManual = true
                                    p.iso = Float(val)
                                }
                            }
                        ),
                        in: Double(appState.deviceBounds.minISO)...Double(appState.deviceBounds.maxISO)
                    )
                    .tint(.orange)

                    Text("ISO \(Int((appState.manualParams.isExposureManual ? appState.manualParams.iso : appState.liveISO).rounded()))")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundColor(.orange)
                        .frame(minWidth: 62, alignment: .trailing)

                    closeTrayButton
                }

            case .wbTint:
                // Dedicated spacious WB + Tint Tray (fixes slider responsiveness & touch targets!)
                HStack(spacing: 6) {
                    trayChip(
                        title: appState.manualParams.isWBManual ? "MANUAL WB" : "AWB",
                        isSelected: appState.manualParams.isWBManual
                    ) { appState.toggleWBManual() }

                    trayChip(
                        title: appState.awbAutoLockOnRecord ? "REC LOCK ON" : "REC LOCK OFF",
                        isSelected: appState.awbAutoLockOnRecord
                    ) { appState.awbAutoLockOnRecord.toggle() }

                    ForEach([3200, 4500, 5600, 6500], id: \.self) { k in
                        let isSel = appState.manualParams.isWBManual && abs(appState.manualParams.wbKelvin - Float(k)) < 150
                        trayChip(title: "\(k)K", isSelected: isSel) {
                            appState.updateWhiteBalance { p in
                                p.isWBManual = true
                                p.wbKelvin = Float(k)
                            }
                        }
                    }
                    Spacer(minLength: 4)
                    closeTrayButton
                }

                HStack(spacing: 10) {
                    Text("WB")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.7))
                        .frame(width: 28, alignment: .leading)

                    Slider(
                        value: Binding(
                            get: { Double(appState.manualParams.isWBManual ? appState.manualParams.wbKelvin : appState.liveWBKelvin) },
                            set: { val in
                                appState.updateWhiteBalance { p in
                                    p.isWBManual = true
                                    p.wbKelvin = Float(val)
                                }
                            }
                        ),
                        in: 2000...10000,
                        step: 50
                    )
                    .tint(.orange)

                    Text("\(Int((appState.manualParams.isWBManual ? appState.manualParams.wbKelvin : appState.liveWBKelvin).rounded()))K")
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .foregroundColor(.orange)
                        .frame(width: 46, alignment: .trailing)

                    Divider().frame(height: 16).background(Color.white.opacity(0.2))

                    Text("TINT")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.7))

                    Slider(
                        value: Binding(
                            get: { Double(appState.manualParams.isWBManual ? appState.manualParams.wbTint : appState.liveWBTint) },
                            set: { val in
                                appState.updateWhiteBalance { p in
                                    p.isWBManual = true
                                    p.wbTint = Float(val)
                                }
                            }
                        ),
                        in: -150...150,
                        step: 1
                    )
                    .tint(.green)

                    Text(String(format: "%+.0f", appState.manualParams.isWBManual ? appState.manualParams.wbTint : appState.liveWBTint))
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .foregroundColor(.green)
                        .frame(width: 34, alignment: .trailing)
                }

            case .focus:
                HStack(spacing: 8) {
                    trayChip(
                        title: appState.manualParams.isFocusManual ? "MF" : "AF",
                        isSelected: appState.manualParams.isFocusManual
                    ) { appState.toggleFocusManual() }

                    if appState.deviceBounds.supportsManualFocus {
                        Slider(
                            value: Binding(
                                get: { Double(appState.manualParams.isFocusManual ? appState.manualParams.focusLensPosition : appState.liveFocusPosition) },
                                set: { val in
                                    appState.updateFocus { p in
                                        p.isFocusManual = true
                                        p.focusLensPosition = Float(val)
                                    }
                                }
                            ),
                            in: 0.0...1.0
                        )
                        .tint(.cyan)

                        Text(String(format: "%.2f", appState.manualParams.isFocusManual ? appState.manualParams.focusLensPosition : appState.liveFocusPosition))
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundColor(.cyan)
                    } else {
                        Text("\(appState.selectedLens.label) = Fixed Focus")
                            .font(.caption)
                            .foregroundColor(.orange)
                    }

                    trayChip(title: "PEAK", isSelected: appState.enablePeaking) {
                        appState.enablePeaking.toggle()
                        appState.syncPipelineRenderConfig()
                    }
                    closeTrayButton
                }

            case .exposureEV:
                HStack(spacing: 8) {
                    trayChip(title: "AE/AF/WB LOCK", isSelected: appState.isAEAFWBLocked) {
                        appState.toggleAEAFWBLock()
                    }
                    Text("EV")
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.75))
                    Slider(
                        value: Binding(
                            get: { Double(appState.manualParams.exposureBiasEV) },
                            set: { val in
                                appState.updateExposure { p in
                                    p.isExposureManual = false
                                    p.exposureBiasEV = Float(val)
                                }
                            }
                        ),
                        in: -2.0...2.0,
                        step: 0.25
                    )
                    .tint(.white)
                    Text(String(format: "%+.2f", appState.manualParams.exposureBiasEV))
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundColor(.white)
                        .frame(width: 42, alignment: .trailing)
                    closeTrayButton
                }

            case .assistGuides:
                HStack(spacing: 6) {
                    trayChip(title: "GDA 709", isSelected: appState.enableGammaAssist) {
                        appState.enableGammaAssist.toggle()
                        appState.syncPipelineRenderConfig()
                    }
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
                    Divider().frame(height: 16).background(Color.white.opacity(0.25))
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 5) {
                            ForEach(FrameGuideOption.allCases) { g in
                                trayChip(title: g.shortLabel, isSelected: appState.frameGuide == g) {
                                    appState.frameGuide = g
                                }
                            }
                        }
                    }
                    closeTrayButton
                }

            case .audioQuick:
                HStack(spacing: 6) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(appState.audioInputs) { input in
                                trayChip(
                                    title: input.name,
                                    isSelected: appState.activeAudioInputName.localizedCaseInsensitiveContains(input.name)
                                ) { appState.selectAudioInput(uid: input.id) }
                            }
                        }
                    }
                    closeTrayButton
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color(red: 0.07, green: 0.08, blue: 0.11).opacity(0.94))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.white.opacity(0.18), lineWidth: 0.8))
    }

    private var closeTrayButton: some View {
        Button {
            withAnimation(.easeOut(duration: 0.15)) { activeTray = nil }
        } label: {
            Image(systemName: "xmark.circle.fill")
                .foregroundColor(.white.opacity(0.65))
        }
        .buttonStyle(.plain)
    }

    private func trayChip(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                .foregroundColor(isSelected ? .black : .white)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(isSelected ? Color.orange : Color.white.opacity(0.14))
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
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
            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            .foregroundColor(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(tint.opacity(0.88))
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private var permissionDeniedOverlay: some View {
        VStack(spacing: 14) {
            Image(systemName: "camera.fill").font(.system(size: 36)).foregroundColor(.orange)
            Text("Izin Kamera Diperlukan").font(.headline).foregroundColor(.white)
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
        abs(fps.rounded() - fps) < 0.05 ? "\(Int(fps.rounded()))" : String(format: "%.2f", fps)
    }
}
