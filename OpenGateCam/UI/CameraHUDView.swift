import AVKit
import SwiftUI
import UIKit

// MARK: - Right-Side Blackmagic Parameter Panels

private enum ActiveRightPanel: Equatable {
    case lensAndZoom   // Dual-column: Digital Zoom (left) + Physical Lenses (right)
    case fps
    case shutter
    case iso
    case wb
    case tint
    case format
    case focus
    case exposureEV
    case assistGuides
    case audioQuick
    case lutMenu
    case proModes
}

private enum DedicatedProMode: String, Identifiable {
    case multiCam
    case rawTimeLapse
    case cinemaDepth

    var id: String { rawValue }
}

// MARK: - Blackmagic Camera-Style Landscape HUD (Right-Docked Parameter Panels)

struct CameraHUDView: View {
    @ObservedObject var appState: AppState

    @State private var activePanel: ActiveRightPanel?
    @State private var presentedSettingsTab: SettingsTab?
    @State private var showMediaBrowser = false
    @State private var presentedProMode: DedicatedProMode?

    private let bmBlue = Color(red: 0.23, green: 0.62, blue: 1.0)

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

            // Isolated hardware capture listener (Volume / Bluetooth / AirPods) — zero hit-testing interference!
            Color.clear
                .frame(width: 1, height: 1)
                .allowsHitTesting(false)
                .modifier(
                    HardwareCaptureTriggerModifier(
                        isEnabled: appState.enableVolumeButtonRecord && presentedSettingsTab == nil && !showMediaBrowser && presentedProMode == nil
                    ) {
                        appState.toggleRecording()
                    }
                )

            if appState.permissionState == .denied {
                permissionDeniedOverlay
            } else {
                HStack(spacing: 0) {
                    viewfinderPane
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                        .zIndex(0)

                    rightToolStrip
                        .zIndex(10)

                    rightNavigationSidebar
                        .zIndex(20)
                }
                .ignoresSafeArea(.container, edges: [.top, .bottom])
            }

            if appState.isOLEDDimmed {
                oledDimmerOverlay
                    .zIndex(999)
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
        .fullScreenCover(item: $presentedProMode, onDismiss: {
            appState.resumeMainSessionAfterSpecialMode()
        }) { mode in
            switch mode {
            case .multiCam:
                MultiCamOpenGateView(clipStore: appState.clipStore) {
                    presentedProMode = nil
                }
                .preferredColorScheme(.dark)
            case .rawTimeLapse:
                RAWTimeLapseView(clipStore: appState.clipStore) {
                    presentedProMode = nil
                }
                .preferredColorScheme(.dark)
            case .cinemaDepth:
                CinemaDepthView(clipStore: appState.clipStore) {
                    presentedProMode = nil
                }
                .preferredColorScheme(.dark)
            }
        }
    }

    // MARK: - Main Viewfinder Pane

    private var viewfinderPane: some View {
        ZStack {
            // Live Zero-Copy Metal Preview + Exact Video-Rect Tap-to-Focus & Double-Tap AF Reset
            GeometryReader { geo in
                let videoRect = Self.fittedVideoRect(in: geo.size, videoAspect: sourceAspectRatio)

                ZStack {
                    MetalPreviewView(
                        pipeline: appState.metalPipeline,
                        resolution: appState.viewfinderResolution
                    )
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        appState.clearSubjectTracking()
                    }
                    .onTapGesture(count: 1) { location in
                        if videoRect.width > 1, videoRect.height > 1, videoRect.contains(location) {
                            let uv = CGPoint(
                                x: (location.x - videoRect.minX) / videoRect.width,
                                y: (location.y - videoRect.minY) / videoRect.height
                            )
                            appState.handleTapToFocus(atPreviewNormalizedPoint: uv)
                        } else if activePanel != nil {
                            withAnimation(.easeOut(duration: 0.16)) { activePanel = nil }
                        }
                    }

                    // Center Focus Area Reticle (when Focus Area = Center)
                    if appState.manualParams.focusAreaMode == .center && appState.subjectTrackingState == nil {
                        TrackingCornerBrackets()
                            .stroke(Color.white.opacity(0.75), lineWidth: 1.4)
                            .frame(width: 58, height: 58)
                            .position(x: videoRect.midX, y: videoRect.midY)
                            .allowsHitTesting(false)
                    }

                    // Plain Tap-to-Focus 2-Second Box (when Subject Tracking is OFF)
                    if let tapUV = appState.tapFocusIndicatorUV, appState.subjectTrackingState == nil {
                        let px = videoRect.minX + tapUV.x * videoRect.width
                        let py = videoRect.minY + tapUV.y * videoRect.height
                        TrackingCornerBrackets()
                            .stroke(bmBlue, lineWidth: 2.0)
                            .frame(width: 60, height: 60)
                            .position(x: px, y: py)
                            .allowsHitTesting(false)
                    }

                    // Animated Hybrid Subject Tracking Reticle (when Subject Tracking is ON)
                    if let track = appState.subjectTrackingState {
                        subjectTrackingReticle(state: track, in: videoRect)
                            .allowsHitTesting(false)
                    }
                }
            }

            // Viewport Frame Guides
            FrameGuidesOverlayView(
                guide: appState.frameGuide,
                sourceAspectRatio: sourceAspectRatio
            )

            // Virtual Horizon / Electronic Level (100 Hz CoreMotion)
            if appState.showVirtualHorizon {
                HorizonLevelOverlayView(
                    rollDegrees: appState.horizonRollDegrees,
                    pitchDegrees: appState.horizonPitchDegrees
                )
                .allowsHitTesting(false)
            }

            // Top & Bottom Subtle Vignettes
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

            // Main HUD Frame + Right-Docked Blackmagic Control Overlay
            VStack(spacing: 0) {
                topBlackmagicBar
                    .padding(.horizontal, 8)
                    .padding(.top, 5)

                // Middle Zone: Left/Top Badges + Right-Docked Parameter Overlay
                ZStack(alignment: .topTrailing) {
                    VStack(alignment: .leading, spacing: 0) {
                        secondaryStatusStrip
                            .padding(.horizontal, 8)
                            .padding(.top, 3)

                        // 2-Second Floating WB Pop-up Pill
                        if let wbPopup = appState.wbPopupMessage {
                            HStack {
                                Spacer()
                                Text(wbPopup)
                                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(Color.black.opacity(0.78))
                                    .clipShape(Capsule())
                                    .overlay(Capsule().stroke(bmBlue.opacity(0.75), lineWidth: 1))
                                Spacer()
                            }
                            .padding(.top, 10)
                            .transition(.opacity.combined(with: .scale(scale: 0.94)))
                        }

                        Spacer()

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
                        .frame(maxWidth: .infinity)
                        .padding(.bottom, 4)
                    }

                    // Right-Side Blackmagic Panel (ISO, Shutter, WB, Tint, Dual Lens+Zoom, etc.)
                    if let panel = activePanel {
                        rightSidePanelContainer(for: panel)
                            .padding(.trailing, 4)
                            .padding(.vertical, 4)
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                bottomBlackmagicBar
                    .padding(.horizontal, 8)
                    .padding(.bottom, 7)
            }
        }
    }

    // MARK: - Top Blackmagic Status Bar (Active Item Highlights Solid Blue Like Screenshot)

    private var topBlackmagicBar: some View {
        HStack(alignment: .center, spacing: 5) {
            // Left group: REAL LENS | FPS | SHUTTER | IRIS
            HStack(spacing: 7) {
                topParamButton(
                    label: appState.selectedLens.isFront ? "FRONT" : "LENS",
                    value: appState.selectedLens.focalLengthLabel,
                    isSelected: activePanel == .lensAndZoom,
                    isLocked: false
                ) { togglePanel(.lensAndZoom) }

                topParamButton(
                    label: "FPS",
                    value: formatFPSCompact(appState.targetFPS),
                    isSelected: activePanel == .fps,
                    isLocked: false
                ) { togglePanel(.fps) }
                .disabled(appState.isRecording)

                topParamButton(
                    label: "SHUTTER",
                    value: appState.formattedShutterReadout,
                    isSelected: activePanel == .shutter,
                    isLocked: appState.manualParams.isShutterLocked || appState.manualParams.isExposureManual
                ) { togglePanel(.shutter) }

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

            // Center Cinema Timecode
            Text(appState.formattedTimecode)
                .font(.system(size: 17, weight: .semibold, design: .monospaced))
                .foregroundColor(appState.isRecording ? .red : .white)
                .fixedSize(horizontal: true, vertical: false)
                .shadow(color: .black.opacity(0.85), radius: 2, x: 0, y: 1)

            Spacer(minLength: 2)

            // Right group: ISO | WB | TINT | Format Badge | Battery
            HStack(spacing: 7) {
                topParamButton(
                    label: appState.isExpandableISOActive ? "ISO EXT" : "ISO",
                    value: "\(Int((appState.manualParams.isExposureManual ? appState.manualParams.iso : appState.liveISO).rounded()))",
                    isSelected: activePanel == .iso,
                    isLocked: appState.manualParams.isExposureManual || appState.isExposureLockedForRecord
                ) { togglePanel(.iso) }

                topParamButton(
                    label: "WB",
                    value: "\(Int((appState.manualParams.isWBManual ? appState.manualParams.wbKelvin : appState.liveWBKelvin).rounded()))K",
                    isSelected: activePanel == .wb,
                    isLocked: appState.manualParams.isWBManual || appState.isAWBLockedForRecord
                ) { togglePanel(.wb) }

                topParamButton(
                    label: "TINT",
                    value: "\(Int((appState.manualParams.isWBManual ? appState.manualParams.wbTint : appState.liveWBTint).rounded()))",
                    isSelected: activePanel == .tint,
                    isLocked: false
                ) { togglePanel(.tint) }

                // Format / Aspect Badge (OG 3K 4:3 or 4K 16:9)
                Button {
                    togglePanel(.format)
                } label: {
                    VStack(spacing: 0) {
                        Text(appState.captureMode.badgeTop)
                            .font(.system(size: 8.5, weight: .heavy))
                            .foregroundColor(activePanel == .format ? .white : .black)
                            .frame(minWidth: 32)
                            .padding(.horizontal, 3.5)
                            .padding(.vertical, 1)
                            .background(activePanel == .format ? bmBlue : Color.white)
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
                        .foregroundColor(isSelected ? .white : .white.opacity(0.68))
                        .lineLimit(1)
                    if isLocked {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 6.5, weight: .bold))
                            .foregroundColor(.white)
                            .padding(1.5)
                            .background(isSelected ? Color.black.opacity(0.35) : bmBlue)
                            .clipShape(RoundedRectangle(cornerRadius: 2))
                    }
                }
                Text(value)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, isSelected ? 5 : 2)
            .padding(.vertical, 2)
            .background(isSelected ? bmBlue : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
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

    // MARK: - Secondary Status Row (Left-Aligned Badges; Leaves Right Clear for Panels)

    private var secondaryStatusStrip: some View {
        HStack(spacing: 6) {
            // Thermal Status Badge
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
            .overlay(RoundedRectangle(cornerRadius: 3).stroke(appState.thermalLevel.color.opacity(0.55), lineWidth: 0.7))

            // LUT Badge (opens right-side LUT & Gamma Assist panel)
            Button {
                togglePanel(.lutMenu)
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

            // Flash / Torch Intensity Badge
            if appState.torchLevel > 0.005 {
                Button {
                    togglePanel(.exposureEV)
                } label: {
                    HStack(spacing: 2.5) {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 8, weight: .bold))
                        Text("\(Int((appState.torchLevel * 100.0).rounded()))%")
                            .font(.system(size: 8, weight: .heavy, design: .monospaced))
                    }
                    .foregroundColor(.black)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.yellow)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
                }
                .buttonStyle(.plain)
            }

            // Expandable ISO Digital Gain Badge
            if appState.isExpandableISOActive {
                Button {
                    togglePanel(.iso)
                } label: {
                    Text(String(format: "EXT +%.1fEV", appState.expandableISOBoostEV))
                        .font(.system(size: 8, weight: .heavy, design: .monospaced))
                        .foregroundColor(.black)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.orange)
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                }
                .buttonStyle(.plain)
            }

            // Gamma Display Assist Badge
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

            if appState.isGCSVReady || appState.isGCSVRecordingActive {
                HStack(spacing: 3) {
                    Circle()
                        .fill(appState.isGCSVRecordingActive ? Color.red : Color.white)
                        .frame(width: 5, height: 5)
                    Text(appState.isGCSVRecordingActive ? "GCSV REC" : "GCSV")
                        .font(.system(size: 8, weight: .bold, design: .monospaced))
                        .foregroundColor(appState.isGCSVRecordingActive ? .red : .white)
                }
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Color.black.opacity(0.55))
                .clipShape(RoundedRectangle(cornerRadius: 3))
            }

            if appState.isDigitalZoomActive {
                Button {
                    togglePanel(.lensAndZoom)
                } label: {
                    Text("ZOOM \(appState.effectiveFocalLengthLabel)")
                        .font(.system(size: 8, weight: .heavy, design: .monospaced))
                        .foregroundColor(.black)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.orange)
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                }
                .buttonStyle(.plain)
            }

            if let track = appState.subjectTrackingState {
                Button {
                    appState.clearSubjectTracking()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: track.isFaceLocked ? "face.smiling" : "scope")
                            .font(.system(size: 8.5, weight: .bold))
                        Text(track.isFaceLocked ? "FACE ×" : "TRACK ×")
                            .font(.system(size: 8, weight: .heavy, design: .monospaced))
                    }
                    .foregroundColor(.black)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.yellow)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
                }
                .buttonStyle(.plain)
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

            if appState.isOffSpeedSlowMoActive {
                Text("SLO-MO \(appState.offSpeedConform.shortLabel)")
                    .font(.system(size: 8, weight: .heavy, design: .monospaced))
                    .foregroundColor(.black)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.cyan)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
            }

            if appState.blackProMistLevel != .off {
                Text("MIST \(appState.blackProMistLevel.shortLabel)")
                    .font(.system(size: 8, weight: .heavy, design: .monospaced))
                    .foregroundColor(.black)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.pink.opacity(0.9))
                    .clipShape(RoundedRectangle(cornerRadius: 3))
            }

            if appState.isRecordingPaused {
                Text("PAUSED")
                    .font(.system(size: 8.5, weight: .heavy, design: .monospaced))
                    .foregroundColor(.black)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.yellow)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
            }

            if appState.externalMonitorManager.isExternalConnected {
                Text("HDMI CLEAN")
                    .font(.system(size: 8, weight: .heavy, design: .monospaced))
                    .foregroundColor(.black)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.green)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
            }

            if activePanel == nil {
                Spacer()
                Text("\(appState.codec.shortLabel) • \(Int(appState.bitrateMbps))M • \(appState.viewfinderResolution.shortLabel)")
                    .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.62))
                    .lineLimit(1)
            }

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

    // MARK: - Right-Docked Blackmagic Parameter Panels (Matches Both Reference Screenshots!)

    @ViewBuilder
    private func rightSidePanelContainer(for panel: ActiveRightPanel) -> some View {
        Group {
            switch panel {
            case .lensAndZoom:
                dualLensAndZoomRightPanel
            case .iso:
                isoRightPanel
            case .shutter:
                shutterRightPanel
            case .wb:
                wbRightPanel
            case .tint:
                tintRightPanel
            case .fps:
                fpsRightPanel
            case .format:
                formatRightPanel
            case .focus:
                focusRightPanel
            case .exposureEV:
                exposureEVRightPanel
            case .assistGuides:
                assistGuidesRightPanel
            case .audioQuick:
                audioQuickRightPanel
            case .lutMenu:
                lutRightPanel
            case .proModes:
                proModesRightPanel
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 8)
        .background(
            LinearGradient(
                colors: [Color.black.opacity(0.55), Color.black.opacity(0.82)],
                startPoint: .leading,
                endPoint: .trailing
            )
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.white.opacity(0.14), lineWidth: 0.75)
        )
    }

    // MARK: Panel 1 — Dual-Column Digital Zoom (Bezier + Toggleable Manual Slider) + Real Physical Lenses

    private var dualLensAndZoomRightPanel: some View {
        HStack(alignment: .center, spacing: 10) {
            // OPTIONAL LEFTMOST COLUMN: Manual Zoom Slider (toggled ON/OFF inside Lens menu!)
            if appState.showZoomSliderInLensPanel {
                VerticalBlackmagicDial(
                    value: Binding(
                        get: { appState.targetFocalLengthMM },
                        set: { appState.setFocalLengthMM($0) }
                    ),
                    range: appState.selectedLens.nativeFocalLengthMM...(appState.selectedLens.nativeFocalLengthMM * 4.0),
                    displayText: appState.effectiveFocalLengthLabel,
                    accentColor: .orange,
                    showHeaderValue: true
                )
                .transition(.move(edge: .trailing).combined(with: .opacity))

                Divider()
                    .frame(maxHeight: 210)
                    .background(Color.white.opacity(0.16))
            }

            // MIDDLE COLUMN: Smooth Bezier Digital Zoom Presets (85mm / 50mm / 35mm / 1x) + +/- + Slider Toggle
            VStack(spacing: 5) {
                ForEach([FocalLengthPreset.mm85, .mm50, .mm35]) { preset in
                    let enabled = preset.focalMM >= appState.selectedLens.nativeFocalLengthMM - 0.5
                    let selected = appState.isDigitalZoomActive && abs(appState.targetFocalLengthMM - preset.focalMM) <= 2.0
                    Button {
                        appState.selectDigitalZoomPreset(preset)
                    } label: {
                        Text(preset.label)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(selected ? .white : .white.opacity(enabled ? 0.92 : 0.3))
                            .frame(width: 48, height: 32)
                            .background(selected ? bmBlue : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(!enabled)
                }

                // Native 1x Smooth Bezier Reset Button
                Button {
                    appState.resetDigitalZoomToNative()
                } label: {
                    Text("1×")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 48, height: 36)
                        .background(!appState.isDigitalZoomActive ? bmBlue : Color.white.opacity(0.14))
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)

                // Fine +/- Step Buttons
                HStack(spacing: 4) {
                    Button {
                        appState.stepFocalLengthMM(by: -2.0)
                    } label: {
                        Image(systemName: "minus")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 22, height: 20)
                            .background(Color.white.opacity(0.14))
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                    .buttonStyle(.plain)

                    Button {
                        appState.stepFocalLengthMM(by: 2.0)
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 22, height: 20)
                            .background(Color.white.opacity(0.14))
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                    .buttonStyle(.plain)
                }

                // Toggle Manual Zoom Slider ON / OFF right inside Lens Menu!
                Button {
                    withAnimation(.easeOut(duration: 0.18)) {
                        appState.showZoomSliderInLensPanel.toggle()
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "slider.vertical.3")
                            .font(.system(size: 9.5, weight: .bold))
                        Text(appState.showZoomSliderInLensPanel ? "ON" : "SLD")
                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    }
                    .foregroundColor(appState.showZoomSliderInLensPanel ? .black : .white.opacity(0.85))
                    .frame(width: 48, height: 22)
                    .background(appState.showZoomSliderInLensPanel ? Color.orange : Color.white.opacity(0.14))
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)
            }

            Divider()
                .frame(maxHeight: 210)
                .background(Color.white.opacity(0.16))

            // RIGHT COLUMN: Real Physical Lenses (52mm, 26mm, 13mm, Front)
            VStack(spacing: 8) {
                let orderedLenses: [CameraLens] = [.telephoto, .wide, .ultraWide, .front]
                ForEach(orderedLenses.filter { appState.availableLenses.contains($0) }) { lens in
                    let isSelected = appState.selectedLens == lens
                    Button {
                        appState.selectLens(lens)
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: lens.isFront ? "person.crop.square" : "camera.aperture")
                                .font(.system(size: 18, weight: .regular))
                            Text(lens.isFront ? "Front" : lens.focalLengthLabel)
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .frame(width: 50, height: 46)
                        .background(isSelected ? bmBlue : Color.clear)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(appState.isRecording)
                }
            }
        }
    }

    // MARK: Panel 2 — ISO Right-Side Logarithmic Vertical Dial, Presets & Expandable 25600

    private var isoRightPanel: some View {
        let minISO = max(Double(appState.deviceBounds.minISO), 16.0)
        let maxISO = max(Double(appState.effectiveMaxISO), minISO + 1.0)
        let hwMaxISO = Double(appState.deviceBounds.maxISO)
        let currentISO = min(max(Double(appState.manualParams.isExposureManual ? appState.manualParams.iso : appState.liveISO), minISO), maxISO)
        let isExtActive = appState.isExpandableISOActive

        let candidatePresets: [Float] = appState.enableExpandableISO
            ? [25600, 12800, 6400, 3200, 1600, 800, 400, 200, 100, 50]
            : [3200, 1600, 800, 400, 200, 100, 50]
        let presets = candidatePresets.filter {
            Double($0) >= minISO - 0.5 && Double($0) <= maxISO + 0.5
        }

        return VStack(spacing: 7) {
            HStack(alignment: .center, spacing: 10) {
                // Left: Logarithmic Vertical Drag Wheel (smooth per-stop sweep from minISO up to 25600!)
                VerticalBlackmagicDial(
                    value: Binding(
                        get: { log2(max(currentISO, 1.0)) },
                        set: { logVal in
                            let rawISO = pow(2.0, logVal)
                            let snapped: Double
                            if rawISO >= 6400 {
                                snapped = (rawISO / 400.0).rounded() * 400.0
                            } else if rawISO >= 1600 {
                                snapped = (rawISO / 100.0).rounded() * 100.0
                            } else if rawISO >= 400 {
                                snapped = (rawISO / 25.0).rounded() * 25.0
                            } else {
                                snapped = (rawISO / 10.0).rounded() * 10.0
                            }
                            let finalISO = min(max(snapped, minISO), maxISO)
                            appState.updateExposure { p in
                                p.isExposureManual = true
                                p.iso = Float(finalISO)
                            }
                        }
                    ),
                    range: log2(minISO)...log2(maxISO),
                    displayText: isExtActive ? "\(Int(currentISO.rounded())) EXT" : "\(Int(currentISO.rounded()))",
                    accentColor: isExtActive ? .orange : bmBlue
                )

                // Right: Scrollable Stacked Preset Numbers (up to 25600 when Expandable ISO ON)
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 4) {
                        ForEach(presets, id: \.self) { isoVal in
                            let isExtPreset = Double(isoVal) > hwMaxISO + 1.0
                            let isSel = appState.manualParams.isExposureManual && abs(currentISO - Double(isoVal)) < (Double(isoVal) * 0.12)
                            Button {
                                appState.updateExposure { p in
                                    p.isExposureManual = true
                                    p.iso = isoVal
                                }
                            } label: {
                                Text("\(Int(isoVal))")
                                    .font(.system(size: 11.5, weight: isSel ? .bold : .medium, design: .monospaced))
                                    .foregroundColor(isSel ? .white : (isExtPreset ? .orange : .white.opacity(0.88)))
                                    .frame(width: 48, height: 22)
                                    .background(isSel ? (isExtPreset ? Color.orange : bmBlue) : Color.white.opacity(0.06))
                                    .clipShape(RoundedRectangle(cornerRadius: 5))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 175)
            }

            // Bottom Auto / Manual + Auto-Lock + EXT 25K Chips
            HStack(spacing: 5) {
                panelChip(
                    title: appState.manualParams.isExposureManual ? "MAN" : "AUTO",
                    isSelected: !appState.manualParams.isExposureManual,
                    activeColor: bmBlue
                ) { appState.toggleExposureManual() }

                panelChip(
                    title: "LOCK",
                    isSelected: appState.isoAutoLockOnRecord,
                    activeColor: .orange
                ) { appState.isoAutoLockOnRecord.toggle() }

                panelChip(
                    title: "25K",
                    isSelected: appState.enableExpandableISO,
                    activeColor: .orange
                ) { appState.setExpandableISO(!appState.enableExpandableISO) }
            }
        }
    }

    // MARK: Panel 3 — Unified Shutter (1/4 Slow Shutter -> 1/8000 Max) on Right Side

    private var shutterRightPanel: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                // Scrollable Full Shutter Speed List (1/4 .. 1/8000)
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 4) {
                        ForEach(unifiedShutterDenominators, id: \.self) { denom in
                            let sec = 1.0 / Double(denom)
                            let isSlow = sec > (1.0 / max(appState.targetFPS, 1.0)) + 0.002
                            let isSel = appState.manualParams.isShutterManual &&
                                !appState.manualParams.lock180ShutterAngle &&
                                abs(appState.manualParams.shutterSeconds - sec) < (sec * 0.12)
                            Button {
                                appState.updateExposure { p in
                                    p.isShutterManual = true
                                    p.lock180ShutterAngle = false
                                    p.shutterSeconds = sec
                                }
                            } label: {
                                Text("1/\(denom)")
                                    .font(.system(size: 12, weight: isSel ? .bold : .medium, design: .monospaced))
                                    .foregroundColor(isSel ? .white : (isSlow ? .orange : .white.opacity(0.9)))
                                    .frame(width: 58, height: 24)
                                    .background(isSel ? bmBlue : Color.white.opacity(0.08))
                                    .clipShape(RoundedRectangle(cornerRadius: 5))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(height: 176)

                // Right Column: Quick Modes (180° Lock, Auto, Unit)
                VStack(spacing: 7) {
                    panelChip(
                        title: "180°",
                        isSelected: appState.manualParams.lock180ShutterAngle,
                        activeColor: bmBlue
                    ) { appState.toggleShutter180Lock() }

                    panelChip(
                        title: appState.manualParams.isShutterLocked ? "LOCK" : "AUTO",
                        isSelected: !appState.manualParams.isShutterLocked,
                        activeColor: bmBlue
                    ) { appState.toggleShutterManual() }

                    Divider().frame(width: 44).background(Color.white.opacity(0.2))

                    ForEach([4, 8, 48, 60, 120], id: \.self) { quickDenom in
                        let sec = 1.0 / Double(quickDenom)
                        Button {
                            appState.updateExposure { p in
                                p.isShutterManual = true
                                p.lock180ShutterAngle = false
                                p.shutterSeconds = sec
                            }
                        } label: {
                            Text("1/\(quickDenom)")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundColor(quickDenom < Int(appState.targetFPS) ? .orange : .white.opacity(0.85))
                                .frame(width: 46, height: 22)
                                .background(Color.white.opacity(0.08))
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    // MARK: Panel 4 — Clean Icon-Only White Balance Menu (Shows 2-Second Pop-up on Selection)

    private var wbRightPanel: some View {
        let currentK = appState.manualParams.isWBManual ? appState.manualParams.wbKelvin : appState.liveWBKelvin
        let wbPresets: [(name: String, icon: String, kelvin: Float)] = [
            ("Shade",       "cloud.fill",       7500),
            ("Cloudy",      "cloud.sun.fill",   6500),
            ("Daylight",    "sun.max.fill",     5600),
            ("Fluorescent", "lightbulb.fill",   4300),
            ("Tungsten",    "lamp.desk.fill",   3200),
            ("Warm",        "flame.fill",       2500)
        ]

        return VStack(spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                // Clean vertical Kelvin dial (no text/numbers inside panel; triggers 2s popup on drag)
                VerticalBlackmagicDial(
                    value: Binding(
                        get: { Double(currentK) },
                        set: { val in
                            let snapped = Float((val / 50.0).rounded() * 50.0)
                            appState.updateWhiteBalance { p in
                                p.isWBManual = true
                                p.wbKelvin = snapped
                            }
                            appState.showWBPopup("WB • \(Int(snapped))K")
                        }
                    ),
                    range: 2000...10000,
                    displayText: "",
                    accentColor: bmBlue,
                    showHeaderValue: false
                )

                // Pure Icon-Only WB Preset Column (no text or Kelvin numbers inside buttons!)
                VStack(spacing: 5) {
                    ForEach(wbPresets, id: \.name) { preset in
                        let isSel = appState.manualParams.isWBManual && abs(currentK - preset.kelvin) < 180
                        Button {
                            appState.updateWhiteBalance { p in
                                p.isWBManual = true
                                p.wbKelvin = preset.kelvin
                            }
                            appState.showWBPopup("\(preset.name) • \(Int(preset.kelvin))K")
                        } label: {
                            Image(systemName: preset.icon)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 36, height: 26)
                                .background(isSel ? bmBlue : Color.white.opacity(0.10))
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Compact Icon-Only AWB + Rec-Lock Row
            HStack(spacing: 6) {
                Button {
                    appState.toggleWBManual()
                    appState.showWBPopup(appState.manualParams.isWBManual ? "Manual WB • \(Int(appState.manualParams.wbKelvin))K" : "Auto WB")
                } label: {
                    Text("A")
                        .font(.system(size: 11, weight: .heavy, design: .monospaced))
                        .foregroundColor(.white)
                        .frame(width: 36, height: 24)
                        .background(!appState.manualParams.isWBManual ? bmBlue : Color.white.opacity(0.14))
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)

                Button {
                    appState.awbAutoLockOnRecord.toggle()
                    appState.showWBPopup(appState.awbAutoLockOnRecord ? "AWB Lock on Rec: ON" : "AWB Lock on Rec: OFF")
                } label: {
                    Image(systemName: appState.awbAutoLockOnRecord ? "lock.fill" : "lock.open")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 36, height: 24)
                        .background(appState.awbAutoLockOnRecord ? Color.orange : Color.white.opacity(0.14))
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: Panel 5 — Tint Vertical Dial & Presets on Right Side

    private var tintRightPanel: some View {
        let currentTint = appState.manualParams.isWBManual ? appState.manualParams.wbTint : appState.liveWBTint

        return VStack(spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                VerticalBlackmagicDial(
                    value: Binding(
                        get: { Double(currentTint) },
                        set: { val in
                            appState.updateWhiteBalance { p in
                                p.isWBManual = true
                                p.wbTint = Float(val.rounded())
                            }
                        }
                    ),
                    range: -150...150,
                    displayText: String(format: "%+.0f", currentTint),
                    accentColor: .green
                )

                VStack(spacing: 7) {
                    ForEach([50, 25, 10, 0, -10, -25, -50], id: \.self) { t in
                        let isSel = appState.manualParams.isWBManual && abs(currentTint - Float(t)) < 3
                        Button {
                            appState.updateWhiteBalance { p in
                                p.isWBManual = true
                                p.wbTint = Float(t)
                            }
                        } label: {
                            Text(t > 0 ? "+\(t)" : "\(t)")
                                .font(.system(size: 12, weight: isSel ? .bold : .medium, design: .monospaced))
                                .foregroundColor(.white)
                                .frame(width: 44, height: 22)
                                .background(isSel ? Color.green.opacity(0.8) : Color.clear)
                                .clipShape(RoundedRectangle(cornerRadius: 5))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            panelChip(
                title: appState.manualParams.isWBManual ? "MANUAL WB" : "AWB",
                isSelected: !appState.manualParams.isWBManual,
                activeColor: bmBlue
            ) { appState.toggleWBManual() }
        }
    }

    // MARK: Panel 6 — FPS on Right Side

    private var fpsRightPanel: some View {
        VStack(spacing: 6) {
            Text("FPS")
                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                .foregroundColor(.white.opacity(0.6))
            ForEach(appState.supportedFPSPresets.reversed(), id: \.self) { fps in
                let isSel = abs(appState.targetFPS - fps) < 0.1
                Button {
                    appState.selectFPS(fps)
                } label: {
                    Text("\(formatFPSCompact(fps))")
                        .font(.system(size: 14, weight: isSel ? .bold : .medium, design: .monospaced))
                        .foregroundColor(.white)
                        .frame(width: 58, height: 30)
                        .background(isSel ? bmBlue : Color.white.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: Panel 7 — Format / Aspect (Open Gate 4:3 + 16:9 + Unlocked) on Right Side

    private var formatRightPanel: some View {
        VStack(spacing: 6) {
            Text("FORMAT")
                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                .foregroundColor(.white.opacity(0.6))
            ForEach(CaptureMode.allCases) { mode in
                let isSel = appState.captureMode == mode
                Button {
                    appState.selectCaptureMode(mode)
                } label: {
                    Text(mode.shortLabel)
                        .font(.system(size: 11.5, weight: isSel ? .bold : .medium, design: .monospaced))
                        .foregroundColor(.white)
                        .frame(width: 96, height: 28)
                        .background(isSel ? bmBlue : Color.white.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: Panel 8 — Pro Camera Focus Panel (Wide Auto / Center / Tap / MF + Range All/Near/Far + Track ON/OFF)

    private var focusRightPanel: some View {
        let pos = appState.manualParams.isFocusManual ? appState.manualParams.focusLensPosition : appState.liveFocusPosition
        return HStack(alignment: .center, spacing: 8) {
            // Optional Left Column: Vertical Manual Focus Slider when MF is selected
            if appState.manualParams.focusAreaMode == .manual {
                if appState.deviceBounds.supportsManualFocus {
                    VerticalBlackmagicDial(
                        value: Binding(
                            get: { Double(pos) },
                            set: { val in
                                appState.updateFocus { p in
                                    p.focusAreaMode = .manual
                                    p.isFocusManual = true
                                    p.focusLensPosition = Float(val)
                                }
                            }
                        ),
                        range: 0.0...1.0,
                        displayText: String(format: "%.2f", pos),
                        accentColor: .cyan
                    )
                } else {
                    Text("Fixed\nFocus")
                        .font(.caption2.bold())
                        .foregroundColor(.orange)
                        .multilineTextAlignment(.center)
                        .padding(6)
                }
            }

            // Right Column: Focus Area + Subject Tracking ON/OFF + Focus Range + Smooth AF & Peaking
            VStack(spacing: 5) {
                Text("AREA")
                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.55))

                ForEach(FocusAreaMode.allCases) { mode in
                    panelChip(
                        title: mode.shortLabel,
                        isSelected: appState.manualParams.focusAreaMode == mode,
                        activeColor: bmBlue
                    ) {
                        appState.setFocusAreaMode(mode)
                    }
                }

                Divider().frame(width: 66).background(Color.white.opacity(0.2))

                // Subject Tracking ON / OFF Toggle (OFF = plain tap-to-focus, 0% Vision load)
                panelChip(
                    title: appState.subjectTrackingEnabled ? "TRACK ON" : "TRACK OFF",
                    isSelected: appState.subjectTrackingEnabled,
                    activeColor: .yellow
                ) {
                    appState.setSubjectTrackingEnabled(!appState.subjectTrackingEnabled)
                }

                // Focus Range (ALL / NEAR / FAR)
                HStack(spacing: 3) {
                    ForEach(FocusRangeOption.allCases) { range in
                        let isSel = appState.manualParams.focusRange == range
                        Button {
                            appState.setFocusRange(range)
                        } label: {
                            Text(range.shortLabel)
                                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                .foregroundColor(.white)
                                .frame(width: 28, height: 22)
                                .background(isSel ? bmBlue : Color.white.opacity(0.12))
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                        .buttonStyle(.plain)
                    }
                }

                HStack(spacing: 4) {
                    Button {
                        appState.setSmoothAutoFocus(!appState.manualParams.smoothAutoFocus)
                    } label: {
                        Text("SMTH")
                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                            .foregroundColor(.white)
                            .frame(width: 42, height: 22)
                            .background(appState.manualParams.smoothAutoFocus ? Color.cyan.opacity(0.8) : Color.white.opacity(0.12))
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                    .buttonStyle(.plain)

                    Button {
                        appState.enablePeaking.toggle()
                        appState.syncPipelineRenderConfig()
                    } label: {
                        Text("PEAK")
                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                            .foregroundColor(.white)
                            .frame(width: 42, height: 22)
                            .background(appState.enablePeaking ? Color.green.opacity(0.85) : Color.white.opacity(0.12))
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                    .buttonStyle(.plain)
                }

                // Rack Focus A <-> B (Cubic-Bezier Smooth Transition on 26mm / 52mm)
                if appState.deviceBounds.supportsManualFocus {
                    Divider().frame(width: 84).background(Color.white.opacity(0.2))
                    HStack(spacing: 3) {
                        Button {
                            appState.setRackFocusPointA()
                        } label: {
                            Text(appState.rackFocusPointA == nil ? "SET A" : "A ✓")
                                .font(.system(size: 8, weight: .bold, design: .monospaced))
                                .foregroundColor(.white)
                                .frame(width: 42, height: 21)
                                .background(appState.rackFocusPointA != nil ? Color.cyan.opacity(0.75) : Color.white.opacity(0.12))
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                        .buttonStyle(.plain)

                        Button {
                            appState.setRackFocusPointB()
                        } label: {
                            Text(appState.rackFocusPointB == nil ? "SET B" : "B ✓")
                                .font(.system(size: 8, weight: .bold, design: .monospaced))
                                .foregroundColor(.white)
                                .frame(width: 42, height: 21)
                                .background(appState.rackFocusPointB != nil ? Color.cyan.opacity(0.75) : Color.white.opacity(0.12))
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        appState.triggerRackFocusPull()
                    } label: {
                        Text(appState.isRackFocusRunning ? "PULLING..." : (appState.rackFocusAtB ? "PULL → A" : "PULL → B"))
                            .font(.system(size: 8.5, weight: .heavy, design: .monospaced))
                            .foregroundColor(.black)
                            .frame(width: 87, height: 22)
                            .background((appState.rackFocusPointA != nil && appState.rackFocusPointB != nil) ? Color.cyan : Color.white.opacity(0.25))
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                    .buttonStyle(.plain)
                    .disabled(appState.rackFocusPointA == nil || appState.rackFocusPointB == nil)
                }
            }
        }
    }

    // MARK: Panel 9 — Exposure EV Bias + Flash/Torch 0–100% Slider + AE/AF Lock on Right Side

    private var exposureEVRightPanel: some View {
        let torchPercent = Int((appState.torchLevel * 100.0).rounded())

        return HStack(alignment: .center, spacing: 10) {
            // Left Column: EV Bias Dial + AE/AF Lock
            VStack(spacing: 6) {
                Text("EV BIAS")
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.6))

                VerticalBlackmagicDial(
                    value: Binding(
                        get: { Double(appState.manualParams.exposureBiasEV) },
                        set: { val in
                            appState.updateExposure { p in
                                p.isExposureManual = false
                                p.exposureBiasEV = Float((val * 4.0).rounded() / 4.0)
                            }
                        }
                    ),
                    range: -2.0...2.0,
                    displayText: String(format: "%+.1f EV", appState.manualParams.exposureBiasEV),
                    accentColor: bmBlue
                )

                panelChip(
                    title: "AE/AF LOCK",
                    isSelected: appState.isAEAFWBLocked,
                    activeColor: .orange
                ) { appState.toggleAEAFWBLock() }
            }

            Divider()
                .frame(maxHeight: 205)
                .background(Color.white.opacity(0.18))

            // Right Column: Continuous LED Flash / Torch Slider (0–100%)
            VStack(spacing: 6) {
                HStack(spacing: 3) {
                    Image(systemName: torchPercent > 0 ? "bolt.fill" : "bolt.slash")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(torchPercent > 0 ? .yellow : .white.opacity(0.6))
                    Text("FLASH")
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.6))
                }

                if appState.supportsTorch {
                    VerticalBlackmagicDial(
                        value: Binding(
                            get: { appState.torchLevel * 100.0 },
                            set: { pct in
                                let rounded = pct.rounded()
                                appState.setTorchLevel(rounded <= 0.5 ? 0.0 : rounded / 100.0)
                            }
                        ),
                        range: 0.0...100.0,
                        displayText: torchPercent == 0 ? "OFF" : "\(torchPercent)%",
                        accentColor: .yellow
                    )

                    panelChip(
                        title: torchPercent > 0 ? "OFF" : "50%",
                        isSelected: torchPercent > 0,
                        activeColor: .yellow
                    ) { appState.toggleTorchQuick() }
                } else {
                    Spacer(minLength: 36)
                    VStack(spacing: 4) {
                        Image(systemName: "bolt.slash.fill")
                            .font(.system(size: 18))
                            .foregroundColor(.white.opacity(0.35))
                        Text("NO LED")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundColor(.white.opacity(0.4))
                    }
                    .frame(width: 62)
                    Spacer(minLength: 36)
                }
            }
        }
    }

    // MARK: Panel 10 — Monitor Assist, Scope/EV Toggles & Frame Guides on Right Side

    private var assistGuidesRightPanel: some View {
        VStack(spacing: 5) {
            Text("MONITOR")
                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                .foregroundColor(.white.opacity(0.6))

            HStack(spacing: 4) {
                panelChip(title: "SCOPE", isSelected: appState.showMonitorScope, activeColor: bmBlue) {
                    appState.showMonitorScope.toggle()
                    appState.syncPipelineRenderConfig()
                }
                panelChip(title: "EV MTR", isSelected: appState.showEVMeter, activeColor: .green) {
                    appState.showEVMeter.toggle()
                }
            }

            HStack(spacing: 4) {
                panelChip(title: "LEVEL", isSelected: appState.showVirtualHorizon, activeColor: .green) {
                    appState.showVirtualHorizon.toggle()
                }
                panelChip(title: "GDA 709", isSelected: appState.enableGammaAssist, activeColor: .yellow) {
                    appState.enableGammaAssist.toggle()
                    appState.syncPipelineRenderConfig()
                }
            }
            panelChip(title: "ZEBRA", isSelected: appState.enableZebra, activeColor: bmBlue) {
                appState.enableZebra.toggle()
                appState.syncPipelineRenderConfig()
            }
            panelChip(title: "PEAKING", isSelected: appState.enablePeaking, activeColor: .green) {
                appState.enablePeaking.toggle()
                appState.syncPipelineRenderConfig()
            }
            panelChip(title: "FALSE CLR", isSelected: appState.enableFalseColor, activeColor: .orange) {
                appState.enableFalseColor.toggle()
                appState.syncPipelineRenderConfig()
            }

            Divider().frame(width: 96).background(Color.white.opacity(0.2))

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 4) {
                ForEach(FrameGuideOption.allCases) { g in
                    Button {
                        appState.frameGuide = g
                    } label: {
                        Text(g.shortLabel)
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity, minHeight: 22)
                            .background(appState.frameGuide == g ? bmBlue : Color.white.opacity(0.14))
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(width: 112)

            // Quick C1 / C2 / C3 Camera Preset Recall
            if !appState.savedPresetSlots.isEmpty && !appState.isRecording {
                Divider().frame(width: 96).background(Color.white.opacity(0.2))
                HStack(spacing: 4) {
                    ForEach(1...3, id: \.self) { slot in
                        let exists = appState.savedPresetSlots.contains(slot)
                        Button {
                            appState.loadCameraPreset(slot: slot)
                        } label: {
                            Text("C\(slot)")
                                .font(.system(size: 9, weight: .heavy, design: .monospaced))
                                .foregroundColor(exists ? .black : .white.opacity(0.35))
                                .frame(width: 34, height: 22)
                                .background(exists ? Color.cyan : Color.white.opacity(0.08))
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                        .buttonStyle(.plain)
                        .disabled(!exists)
                    }
                }
            }
        }
    }

    // MARK: Panel 11 — Simplified Mic Mode Quick Picker (Auto / Stereo Full / Back / Front / Ext)

    private var audioQuickRightPanel: some View {
        VStack(spacing: 5) {
            Text("MIC MODE")
                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                .foregroundColor(.white.opacity(0.6))

            ForEach(MicModeOption.allCases) { mode in
                panelChip(
                    title: mode.shortLabel,
                    isSelected: appState.micMode == mode,
                    activeColor: mode == .auto ? .cyan : bmBlue
                ) {
                    appState.setMicMode(mode)
                }
            }

            Text(appState.compactAudioInputName)
                .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                .foregroundColor(.white.opacity(0.72))
                .lineLimit(1)
                .frame(maxWidth: 96)
        }
    }

    // MARK: Panel 12 — Right-Side LUT, Gamma Assist ON/OFF & Embed LUT Panel

    private var lutRightPanel: some View {
        VStack(spacing: 6) {
            Text("LUT & GAMMA")
                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                .foregroundColor(.white.opacity(0.6))

            // 1. Gamma Display Assist ON/OFF Toggle
            Button {
                appState.enableGammaAssist.toggle()
                appState.syncPipelineRenderConfig()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: appState.enableGammaAssist ? "sun.max.fill" : "sun.min")
                        .font(.system(size: 10.5, weight: .bold))
                    Text(appState.enableGammaAssist ? "GAMMA ASSIST: ON" : "GAMMA ASSIST: OFF")
                        .font(.system(size: 9.5, weight: .heavy, design: .monospaced))
                }
                .foregroundColor(appState.enableGammaAssist ? .black : .white)
                .frame(width: 146, height: 28)
                .background(appState.enableGammaAssist ? Color.yellow : Color.white.opacity(0.14))
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)

            // 2. Embed LUT Mode Quick Cycle (Off / Meta-LUT / Display LUT x33)
            Button {
                let all = EmbedLUTMode.allCases
                if let idx = all.firstIndex(of: appState.embedLUTMode) {
                    appState.embedLUTMode = all[(idx + 1) % all.count]
                }
            } label: {
                HStack(spacing: 4) {
                    Text("EMBED:")
                        .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.7))
                    Text(appState.embedLUTMode.shortLabel)
                        .font(.system(size: 9, weight: .heavy, design: .monospaced))
                        .foregroundColor(appState.embedLUTMode == .off ? .white.opacity(0.75) : .cyan)
                }
                .frame(width: 146, height: 22)
                .background(Color.white.opacity(0.10))
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(appState.isRecording)

            Divider().frame(width: 140).background(Color.white.opacity(0.18))

            // 3. 3D LUT Mode Selector (OFF / PREVIEW / BURN-IN)
            HStack(spacing: 4) {
                ForEach(LUTApplicationMode.allCases) { mode in
                    let isSel = appState.lutMode == mode
                    Button {
                        if mode != .off && appState.activeLUT == nil {
                            if let first = appState.savedLUTURLs.first {
                                appState.selectSavedLUT(url: first)
                                appState.lutMode = mode
                                appState.syncPipelineRenderConfig()
                            } else {
                                appState.showTemporaryWarning("Belum ada .cube — impor di Settings → Color & LUT.")
                            }
                        } else {
                            appState.lutMode = mode
                            appState.syncPipelineRenderConfig()
                        }
                    } label: {
                        Text(mode.shortLabel)
                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity, minHeight: 23)
                            .background(isSel ? (mode == .burnIn ? Color.orange : bmBlue) : Color.white.opacity(0.12))
                            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(width: 146)

            // 4. Saved .cube LUT Quick List
            if appState.savedLUTURLs.isEmpty {
                Button {
                    activePanel = nil
                    presentedSettingsTab = .colorLUT
                } label: {
                    Label("Import .cube LUT", systemImage: "plus.circle")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundColor(bmBlue)
                        .frame(width: 146, height: 26)
                        .background(Color.white.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 3) {
                        ForEach(appState.savedLUTURLs, id: \.self) { url in
                            let isActive = appState.activeLUT?.fileURL == url && appState.lutMode != .off
                            Button {
                                appState.selectSavedLUT(url: url)
                            } label: {
                                HStack(spacing: 4) {
                                    Text(url.deletingPathExtension().lastPathComponent)
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer()
                                    if isActive {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 8.5, weight: .bold))
                                    }
                                }
                                .foregroundColor(.white)
                                .padding(.horizontal, 7)
                                .frame(width: 146, height: 24)
                                .background(isActive ? bmBlue : Color.white.opacity(0.10))
                                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 82)
            }
        }
    }

    // MARK: Panel 13 — Dedicated Pro Capture Modes (Multi-Cam 4:3, 12-bit RAW Time-Lapse, Cinema Depth 1080p)

    private var proModesRightPanel: some View {
        VStack(spacing: 6) {
            Text("PRO MODES")
                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                .foregroundColor(.white.opacity(0.6))

            proModeCardButton(
                title: "MULTI-CAM",
                subtitle: "4:3 OG / 16:9 Stab • PiP",
                icon: "rectangle.split.2x1.fill",
                tint: .cyan
            ) {
                launchProMode(.multiCam)
            }

            proModeCardButton(
                title: "RAW DNG TL",
                subtitle: "12-bit Sensor RAW",
                icon: "timelapse",
                tint: .orange
            ) {
                launchProMode(.rawTimeLapse)
            }

            proModeCardButton(
                title: "CINEMA DEPTH",
                subtitle: "1080p Bokeh / Map",
                icon: "f.cursive.circle.fill",
                tint: .yellow
            ) {
                launchProMode(.cinemaDepth)
            }
        }
        .frame(width: 148)
    }

    private func proModeCardButton(
        title: String,
        subtitle: String,
        icon: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(tint)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 10, weight: .heavy, design: .monospaced))
                        .foregroundColor(.white)
                    Text(subtitle)
                        .font(.system(size: 8.5, weight: .medium))
                        .foregroundColor(.white.opacity(0.7))
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .background(Color.white.opacity(0.10))
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(tint.opacity(0.45), lineWidth: 0.8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(appState.isRecording)
    }

    private func launchProMode(_ mode: DedicatedProMode) {
        guard !appState.isRecording else { return }
        activePanel = nil
        appState.pauseMainSessionForSpecialMode {
            presentedProMode = mode
        }
    }

    private func panelChip(
        title: String,
        isSelected: Bool,
        activeColor: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundColor(isSelected && activeColor == .yellow ? .black : .white)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(minWidth: 62)
                .background(isSelected ? activeColor : Color.white.opacity(0.14))
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Bottom Blackmagic Strip (EV Meter + Scopes | Internal Storage | Stereo Audio VU)

    private var bottomBlackmagicBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                if appState.showEVMeter {
                    EVMeterBarView(evOffset: appState.liveExposureOffsetEV)
                }
                if appState.showMonitorScope {
                    ScopesOverlayView(
                        scopeType: appState.scopeType,
                        data: appState.scopeData,
                        profileLabel: appState.isGammaAssistCurrentlyActive
                            ? "\(appState.colorProfile.shortLabel) (709)"
                            : appState.colorProfile.shortLabel
                    ) {
                        appState.scopeType = appState.scopeType.next
                        if appState.scopeType == .off {
                            appState.scopeType = .histogram
                        }
                        appState.syncPipelineRenderConfig()
                    }
                }
            }
            .frame(minWidth: 126, alignment: .leading)

            Spacer(minLength: 4)

            HStack(spacing: 6) {
                if appState.isRecording {
                    // Pause / Resume Recording Button (1-File Stitching)
                    Button {
                        appState.togglePauseRecording()
                    } label: {
                        Image(systemName: appState.isRecordingPaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(appState.isRecordingPaused ? .black : .white)
                            .frame(width: 28, height: 28)
                            .background(appState.isRecordingPaused ? Color.yellow : Color.black.opacity(0.65))
                            .clipShape(Circle())
                            .overlay(Circle().stroke(Color.white.opacity(0.35), lineWidth: 0.8))
                    }
                    .buttonStyle(.plain)

                    // 1-Tap OLED Dimmer Button (Battery & Thermal Saver)
                    Button {
                        appState.isOLEDDimmed = true
                    } label: {
                        Image(systemName: "moon.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(.white.opacity(0.85))
                            .frame(width: 28, height: 28)
                            .background(Color.black.opacity(0.65))
                            .clipShape(Circle())
                            .overlay(Circle().stroke(Color.white.opacity(0.28), lineWidth: 0.8))
                    }
                    .buttonStyle(.plain)
                }

                internalStorageCard
            }

            Spacer(minLength: 4)

            AudioMeterView(
                micName: appState.compactAudioInputName,
                levels: appState.audioMeterLevels
            ) {
                togglePanel(.audioQuick)
            }
        }
    }

    // Compact Storage Pill (Minimal Footprint)
    private var internalStorageCard: some View {
        Button {
            showMediaBrowser = true
        } label: {
            VStack(alignment: .leading, spacing: 2.5) {
                HStack(spacing: 5) {
                    Text(AppState.formatStorageDuration(appState.storageSummary.remainingDuration))
                        .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                        .foregroundColor(.white)
                    Text("•")
                        .font(.system(size: 9))
                        .foregroundColor(.white.opacity(0.45))
                    Text(appState.storageSummary.freeGBText)
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.78))
                }

                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.22))
                        Capsule()
                            .fill(appState.storageSummary.usedFraction > 0.9 ? Color.red : bmBlue)
                            .frame(width: geo.size.width * CGFloat(appState.storageSummary.usedFraction))
                    }
                }
                .frame(width: 106, height: 3)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.black.opacity(0.52))
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 0.7))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Right Inner Tool Column (Matches Blackmagic Screenshots 1 & 2!)

    private var rightToolStrip: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 8)

            // 1. Guides & Assist
            railToolButton(
                systemImage: "viewfinder",
                isActive: activePanel == .assistGuides || appState.enableZebra || appState.enablePeaking || appState.enableFalseColor,
                badgeText: nil
            ) { togglePanel(.assistGuides) }

            Spacer(minLength: 5)

            // 2. Focus (Area: A / C / T / M)
            railToolButton(
                systemImage: "camera.metering.center.weighted",
                isActive: activePanel == .focus || appState.manualParams.focusAreaMode != .wideAuto,
                badgeText: appState.manualParams.focusAreaMode.railBadge
            ) { togglePanel(.focus) }

            Spacer(minLength: 5)

            // 3. Exposure / EV (+/-) & Flash/Torch 0–100%
            railToolButton(
                systemImage: "plusminus.circle",
                isActive: activePanel == .exposureEV || activePanel == .iso || appState.torchLevel > 0.005,
                badgeText: appState.torchLevel > 0.005 ? "⚡" : nil
            ) { togglePanel(.exposureEV) }

            Spacer(minLength: 8)

            // 4. BIG Blackmagic Record Trigger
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

            // 5. Lens & Digital Zoom Dual-Panel Trigger (Matches Screenshot 2 Blue Lens Circle!)
            railToolButton(
                systemImage: "smallcircle.filled.circle",
                isActive: activePanel == .lensAndZoom || appState.isDigitalZoomActive,
                badgeText: appState.isDigitalZoomActive ? "Z" : nil
            ) { togglePanel(.lensAndZoom) }

            Spacer(minLength: 5)

            // 6. LUT & Gamma Assist Right-Side Menu
            Button {
                togglePanel(.lutMenu)
            } label: {
                let lutLit = activePanel == .lutMenu || appState.lutMode != .off || appState.isGammaAssistCurrentlyActive
                VStack(spacing: 3) {
                    Text("LUT")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundColor(activePanel == .lutMenu ? .white : (appState.lutMode != .off ? .black : (appState.isGammaAssistCurrentlyActive ? .black : .white)))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2.5)
                        .background(activePanel == .lutMenu ? bmBlue : (appState.lutMode != .off ? Color.white : (appState.isGammaAssistCurrentlyActive ? Color.yellow : Color.clear)))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(lutLit ? Color.clear : Color.white.opacity(0.8), lineWidth: 1))
                    Circle()
                        .fill(lutLit ? (appState.isGammaAssistCurrentlyActive && appState.lutMode == .off ? Color.yellow : Color.white) : Color.clear)
                        .frame(width: 4, height: 4)
                }
            }
            .buttonStyle(.plain)

            Spacer(minLength: 5)

            // 7. Quick Still-Lock Gyro-EIS Cycle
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
                    .font(.system(size: 20, weight: .light))
                    .foregroundColor(isActive ? bmBlue : .white.opacity(0.9))
                    .frame(width: 42, height: 36)

                if let badge = badgeText {
                    Text(badge)
                        .font(.system(size: 8, weight: .heavy, design: .monospaced))
                        .foregroundColor(isActive ? bmBlue : .white)
                        .offset(x: 0, y: 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Far-Right Blackmagic Navigation Sidebar

    private var rightNavigationSidebar: some View {
        VStack(spacing: 5) {
            Spacer()
            sidebarNavButton(title: "Camera", icon: "video", isSelected: activePanel != .proModes) { activePanel = nil }
            sidebarNavButton(title: "Modes", icon: "square.grid.2x2", isSelected: activePanel == .proModes) { togglePanel(.proModes) }
            sidebarNavButton(title: "Media", icon: "play.rectangle", isSelected: false) { showMediaBrowser = true }
            sidebarNavButton(title: "Gyro", icon: "gyroscope", isSelected: false) { presentedSettingsTab = .stabilization }
            sidebarNavButton(title: "Settings", icon: "gearshape", isSelected: false) { presentedSettingsTab = .recordFormat }
            Spacer()
        }
        .padding(.horizontal, 4)
        .frame(width: 62)
        .background(Color(red: 0.025, green: 0.03, blue: 0.045).ignoresSafeArea(edges: [.trailing, .top, .bottom]))
    }

    private func sidebarNavButton(title: String, icon: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 16, weight: .light))
                Text(title).font(.system(size: 8.5, weight: .medium))
            }
            .foregroundColor(isSelected ? bmBlue : .white.opacity(0.82))
            .frame(width: 54, height: 46)
            .background(isSelected ? Color(red: 0.07, green: 0.14, blue: 0.24) : Color.white.opacity(0.001))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func togglePanel(_ panel: ActiveRightPanel) {
        withAnimation(.easeOut(duration: 0.16)) {
            activePanel = (activePanel == panel) ? nil : panel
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

    private func subjectTrackingReticle(state: SubjectTrackingState, in videoRect: CGRect) -> some View {
        let zoom = CGFloat(max(1.0, appState.currentDigitalZoomFactor))
        let eisCrop = CGFloat(appState.gyroEISLevel.uvScale)
        let combinedScale = max(0.15, min(1.0, eisCrop / zoom))
        let mirror = appState.selectedLens.isFront && appState.mirrorFrontPreview

        // Map full-frame Vision normalized box into current EIS+Zoom cropped & optionally mirrored preview coords
        let rawCenterX = mirror ? (1.0 - state.centerPoint.x) : state.centerPoint.x
        let rawCenterY = state.centerPoint.y

        let viewU = (rawCenterX - 0.5) / combinedScale + 0.5
        let viewV = (rawCenterY - 0.5) / combinedScale + 0.5
        let boxW = max(46, min(150, (state.normalizedRect.width / combinedScale) * videoRect.width))
        let boxH = max(46, min(150, (state.normalizedRect.height / combinedScale) * videoRect.height))

        let posX = videoRect.minX + viewU * videoRect.width
        let posY = videoRect.minY + viewV * videoRect.height
        let isVisible = viewU >= -0.05 && viewU <= 1.05 && viewV >= -0.05 && viewV <= 1.05

        return Group {
            if isVisible {
                ZStack {
                    TrackingCornerBrackets()
                        .stroke(state.isFaceLocked ? Color.green : Color.yellow, lineWidth: 2.0)
                        .frame(width: boxW, height: boxH)

                    Circle()
                        .fill(state.isFaceLocked ? Color.green : Color.yellow)
                        .frame(width: 4, height: 4)
                }
                .position(x: posX, y: posY)
                .animation(.linear(duration: 0.055), value: posX)
                .animation(.linear(duration: 0.055), value: posY)
            }
        }
    }

    private static func fittedVideoRect(in container: CGSize, videoAspect: CGFloat) -> CGRect {
        guard container.width > 0, container.height > 0, videoAspect > 0 else { return .zero }
        let containerAspect = container.width / container.height
        if containerAspect > videoAspect {
            let h = container.height
            let w = h * videoAspect
            return CGRect(x: (container.width - w) * 0.5, y: 0, width: w, height: h)
        } else {
            let w = container.width
            let h = w / videoAspect
            return CGRect(x: 0, y: (container.height - h) * 0.5, width: w, height: h)
        }
    }

    private func formatFPSCompact(_ fps: Double) -> String {
        abs(fps.rounded() - fps) < 0.05 ? "\(Int(fps.rounded()))" : String(format: "%.2f", fps)
    }

    // MARK: - OLED Pure-Black Dimmer Overlay (Thermal & Battery Saver During Long Takes)

    private var oledDimmerOverlay: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(Color.red.opacity(0.65))
                        .frame(width: 8, height: 8)
                    Text(appState.formattedTimecode)
                        .font(.system(size: 20, weight: .semibold, design: .monospaced))
                        .foregroundColor(Color.red.opacity(0.65))
                }
                Text("OLED DIM MODE • Tap layar untuk bangun")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(Color.white.opacity(0.28))
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            appState.isOLEDDimmed = false
        }
    }
}

// MARK: - Hardware Volume / Bluetooth / AirPods Remote Shutter Trigger (iOS 17.2+ Official API)

private struct HardwareCaptureTriggerModifier: ViewModifier {
    let isEnabled: Bool
    let onTrigger: () -> Void

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onCameraCaptureEvent(isEnabled: isEnabled) { event in
                if event.phase == .ended {
                    onTrigger()
                }
            }
        } else {
            content
        }
    }
}

// MARK: - Virtual Horizon / Electronic Level Overlay (100 Hz CoreMotion)

private struct HorizonLevelOverlayView: View {
    let rollDegrees: Float
    let pitchDegrees: Float

    var body: some View {
        let isLevel = abs(rollDegrees) <= 1.2
        let accent: Color = isLevel ? Color.green : Color.white.opacity(0.75)

        ZStack {
            // Fixed center reference ticks
            HStack(spacing: 84) {
                Rectangle()
                    .fill(Color.white.opacity(0.45))
                    .frame(width: 14, height: 1.5)
                Rectangle()
                    .fill(Color.white.opacity(0.45))
                    .frame(width: 14, height: 1.5)
            }

            // Live rotating horizon bar
            Rectangle()
                .fill(accent)
                .frame(width: 72, height: isLevel ? 2.0 : 1.3)
                .rotationEffect(.degrees(Double(-rollDegrees)))
                .shadow(color: .black.opacity(0.8), radius: 2)

            if !isLevel {
                Text(String(format: "%+.0f°", rollDegrees))
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.85))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Color.black.opacity(0.55))
                    .clipShape(Capsule())
                    .offset(y: 18)
            }
        }
    }
}

// MARK: - Cinema Corner Brackets Shape for Subject Tracking

private struct TrackingCornerBrackets: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let len = min(rect.width, rect.height) * 0.26

        // Top-Left
        path.move(to: CGPoint(x: rect.minX, y: rect.minY + len))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX + len, y: rect.minY))

        // Top-Right
        path.move(to: CGPoint(x: rect.maxX - len, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + len))

        // Bottom-Right
        path.move(to: CGPoint(x: rect.maxX, y: rect.maxY - len))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX - len, y: rect.maxY))

        // Bottom-Left
        path.move(to: CGPoint(x: rect.minX + len, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - len))

        return path
    }
}

// MARK: - Blackmagic Vertical Drag Dial (Matches Screenshot 1 Ruler + Blue Pointer)

private struct VerticalBlackmagicDial: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let displayText: String
    let accentColor: Color
    var showHeaderValue: Bool = true

    @State private var dragStartValue: Double?

    var body: some View {
        let normalized = (value - range.lowerBound) / max(range.upperBound - range.lowerBound, 1e-5)

        VStack(spacing: 4) {
            if showHeaderValue && !displayText.isEmpty {
                Text(displayText)
                    .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                    .foregroundColor(.white)
                    .lineLimit(1)
            }

            GeometryReader { geo in
                let h = geo.size.height
                let yPos = h * CGFloat(1.0 - min(max(normalized, 0.0), 1.0))

                ZStack {
                    // Vertical ruler tick marks
                    VStack(spacing: 0) {
                        ForEach(0..<15, id: \.self) { idx in
                            HStack {
                                Spacer()
                                Rectangle()
                                    .fill(Color.white.opacity(idx % 2 == 0 ? 0.45 : 0.22))
                                    .frame(width: idx % 2 == 0 ? 14 : 8, height: 1)
                            }
                            if idx < 14 { Spacer(minLength: 0) }
                        }
                    }

                    // Active pointer line (Blackmagic blue horizontal needle)
                    Rectangle()
                        .fill(accentColor)
                        .frame(width: 24, height: 2.5)
                        .position(x: geo.size.width * 0.5, y: yPos)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { gesture in
                            if dragStartValue == nil {
                                dragStartValue = value
                            }
                            let span = range.upperBound - range.lowerBound
                            let deltaFraction = Double(-gesture.translation.height / max(h, 40.0))
                            let updated = (dragStartValue ?? value) + deltaFraction * span
                            value = min(max(updated, range.lowerBound), range.upperBound)
                        }
                        .onEnded { _ in
                            dragStartValue = nil
                        }
                )
            }
            .frame(width: 44, height: 148)
        }
    }
}
