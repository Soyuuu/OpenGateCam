# OpenGateCam

<p align="center">
  <img src="OpenGateCam/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png" width="160" alt="OpenGateCam App Icon" />
</p>

<p align="center">
  <strong>Pro Cinema Camera App for iPhone 11 Pro (A13 Bionic • iOS 17+)</strong><br />
  Open Gate 4:3 • 16:9 • Custom Adaptive Gyro-EIS • Gyroflow <code>.gcsv</code> • Apple Log / Log 2 • 3D LUT • Stereo Multi-Mic • Blackmagic-Inspired HUD
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Version-v1.2.0%20(Build%208)-orange" alt="Version" />
  <img src="https://img.shields.io/badge/Platform-iOS%2017.0%2B-blue" alt="iOS 17+" />
  <img src="https://img.shields.io/badge/Swift-5.9-F05138" alt="Swift 5.9" />
  <img src="https://img.shields.io/badge/Device-iPhone%2011%20Pro%20(A13)-black" alt="iPhone 11 Pro" />
</p>

---

## Overview

**OpenGateCam** is a native iOS cinema camera app engineered specifically for the **iPhone 11 Pro (A13 Bionic, 4 GB RAM)**. All video processing runs in a **single-pass zero-copy Metal pipeline** (`CVMetalTextureCache`) to maximize quality while staying cool and memory-safe. Builds are automated into an unsigned `.ipa` using **GitHub Actions + XcodeGen** — no local Mac required.

---

## Features

### 1. Cameras, Lenses & Open Gate Formats
- **4 Separate Physical Cameras:** `13mm` Ultra Wide (`0.5x`), `26mm` Wide (`1x`), `52mm` Telephoto (`2x`), and **Front Camera** (`23mm`, with optional mirrored preview).
- **Open Gate 4:3 Presets (`4032×3024` sensor readout):**
  - `4K Open Gate` (`4032×3024` / optional `3840×2880`)
  - `3K Open Gate` (`3072×2304` / optional `2880×2160` — sweet spot for Gyro-EIS)
  - `2K Open Gate` (`2048×1536` / optional `1920×1440`)
- **16:9 Standard Presets:** `4K UHD` (up to 60 fps) and `1080p Full HD` (up to 60/120/240 fps depending on lens).
- **All Unlocked Formats:** Dynamically enumerates every resolution and frame rate range allowed by the A13 firmware.
- **Digital Zoom (`mm`) Separate from Real Lenses:** Dual-column right-side panel with **`35mm`**, **`50mm`**, **`85mm`**, **`1×`** reset, **smooth Cubic-Bezier logarithmic animation** (iPhone-style), `-`/`+` step buttons, and a toggleable **Vertical Zoom Slider (`SLD`/`ON`)**.

### 2. Stabilization (Custom Gyro-EIS & Gyroflow `.gcsv` v1.3)
- **Live Still-Lock Adaptive Gyro-EIS (Metal Shader):**
  - 100 Hz CoreMotion sampling + SLERP + Homography warp (`Off` / `5%` / `10%` / `15%`).
  - **Still-Lock** applies strong stabilization across all active levels (`5%`, `10%`, `15%`) when holding still, then adaptively accelerates during intentional pans/tilts to eliminate rubber-band lag.
- **ISP Stabilization Separation:** Apple native ISP stabilization is locked `Off` in 4:3 Open Gate to prevent session crashes and automatically unlocks (`Standard` / `Cinematic` / `Cinematic Extended`) in **16:9** modes.
- **Gyroflow `.gcsv` v1.3 Sidecar Logger:**
  - Converts video PTS to **`CMClockGetHostTimeClock()`** via `CMSyncConvertTime` (fixing drift between the Audio Hardware Clock and Host Clock).
  - Supports `Auto` / `Always On` / `Off` modes, automatic Landscape Left/Right orientation flipping (`yXZ` ↔ `YxZ`), and per-lens readout time/direction calibration.

### 3. Manual Controls, Pro Focus & Slow Shutter
- **Manual Exposure:** Vertical **ISO** ruler dial with quick presets (`50`–`3200`), unified **Shutter** (`1/4` – `1/8000` + `180°` Angle Lock), and **EV Bias**.
- **Auto ISO & AWB Lock on Record:** Automatically locks exposure and/or white balance when recording starts to prevent mid-clip shifts, then releases on stop.
- **Minimal Icon-Only WB Menu:** Icon presets (`Shade`, `Cloudy`, `Daylight`, `Fluorescent`, `Tungsten`, `Warm`) with a 2-second floating readout popup, plus a dedicated **Tint** (`-150..+150`) dial.
- **Unified Slow Shutter (`1/4` – `1/15`):** Automatically activates when selecting shutter speeds slower than the active FPS (choice of *Native Step-Print* or GPU *Temporal Frame Blend*).
- **Pro Focus & Hybrid Subject Tracking:**
  - **Focus Area:** `AUTO` (Wide), `CENTER`, `TAP` (Spot), `MF` (Manual Focus slider + Peaking).
  - **Focus Range:** `ALL` / `NEAR` / `FAR` (`autoFocusRangeRestriction`).
  - **Hybrid Face + Object Tracking (Vision ANE):** Toggle **ON/OFF** — when ON, tapping locks and tracks subjects with `VNTrackObjectRequest (.accurate)`, Face Auto-Snap, and anti-hunting AF deadzone; when OFF, acts as standard tap-to-focus with `0%` Vision overhead.
  - **Smooth Cinema AF** (`isSmoothAutoFocusEnabled`).

### 4. Color Pipeline, Apple Log / Log 2 & 3D LUTs
- **Color Profiles:** `Rec.709 / Display P3`, **Apple Log (Rec.2020)**, and built-in **Apple Log 2 (Apple Wide Gamut)** using official CIE 1931 primaries (with an optional JSON override slot).
- **Gamma Display Assist (`GDA 709`):** Monitors natural Rec.709 on screen while recording clean Log to disk (toggleable in Settings and the HUD).
- **3D LUT `.cube` Support (17 / 33 / 65-point):** Import from the Files app with `Preview Only` (clean Log file) or `Burn-In` modes.

### 5. Codecs, Metadata & Multi-Mic Stereo Audio
- **Containers & Codecs:** `.mov` / `.mp4` — **H.264**, **HEVC 8-bit**, and **HEVC 10-bit (`Main10` x420 zero-copy)**.
- **Bitrate & GOP:** `15–150 Mbps` + GOP `1 (All-I)` / `12` / `24` / `30`.
- **Rich File Metadata:** Embeds Codec, Bitrate, GOP, Color Space, Gamma/Log Profile, LUT, Lens, Resolution/FPS, ISO/Shutter/WB/Tint, EIS, GCSV, and Mic details into `quickTimeUserData` / `quickTimeMetadata` (`.mov`) and `iTunes` atoms (`.mp4`) for Windows Explorer Properties, MediaInfo, QuickTime, and DaVinci Resolve.
- **Multi-Mic Stereo & External Audio:**
  - **`All Built-In Mics (Auto Stereo / Omni)`** mode with `setPreferredInputNumberOfChannels(2)`, selectable `dataSource`, **Polar Pattern** (`Stereo` / `Omni` / `Cardioid` / `Subcardioid`), and a live **`ST`** / **`1CH`** badge on the VU meter.
  - Lightning / USB / Bluetooth mic support with automatic hot-plug fallback and **vDSP Stereo Peak/RMS VU Metering**.

### 6. Blackmagic-Inspired UI, Monitoring & Persistence
- **Landscape HUD:** All parameter controls open cleanly in right-side docked panels with active blue highlights.
- **Viewfinder Resolution Cap:** Select `360p` / `720p` / `1080p` / `MAX` with event-driven frame redraws to eliminate judder and reduce A13 heat.
- **Monitoring Tools:** **EV Light Meter (`-3..0..+3 EV`)**, **Histogram / Waveform / RGB Parade** (`320×240`, independently toggleable), **Zebra**, **Focus Peaking**, **False Color**, **Frame Guides** (`3×3`, `2.39:1`, `16:9`, `1:1`, `9:16`), and **Thermal Badge** (`COOL`/`WARM`/`HOT`/`CRIT`).
- **In-App Media Browser:** Preview clips, share video and `.gcsv` sidecars, export to Photos, or delete files directly from `Documents/Clips/`.
- **Persistent Settings:** All camera, color, audio, focus, stabilization, and UI settings auto-save to `UserDefaults` across app restarts.

---

## Download & Sideload (No Mac Required)

1. Open the **[Actions](../../actions)** tab in this repository.
2. Select the latest green **`Build iOS IPA`** workflow run.
3. Download the **`OpenGateCam-IPA`** artifact and extract `OpenGateCam.ipa`.
4. Sideload to your iPhone 11 Pro using **SideStore**, **AltStore**, or **LiveContainer**.

---

## Repository Structure

```text
OpenGateCam/
├── project.yml                         # XcodeGen spec (iOS 17.0+, Swift 5.9)
├── SPEC.md                             # Master technical specification
├── .github/workflows/build.yml         # CI build for unsigned .ipa (macos-15)
└── OpenGateCam/
    ├── Info.plist
    ├── Assets.xcassets/AppIcon.appiconset/
    ├── App/
    │   ├── OpenGateCamApp.swift
    │   └── AppState.swift              # Single source of truth + auto-save settings
    ├── Camera/
    │   ├── CameraEngine.swift          # AVCaptureSession, lens switching, CMSyncConvertTime
    │   ├── FormatCatalog.swift         # Open Gate 4:3, 16:9 & All Unlocked enumerator
    │   ├── ManualControls.swift        # ISO, Shutter/Slow Shutter, WB/Tint, Focus Area/Range
    │   └── SubjectTracker.swift        # Hybrid Face + Object Vision ANE tracker
    ├── Motion/
    │   ├── GyroEISController.swift     # 100 Hz CoreMotion, Still-Lock adaptive SLERP, homography
    │   └── GCSVLogger.swift            # Sidecar .gcsv v1.3 (Gyroflow compatible)
    ├── Render/
    │   ├── MetalPipeline.swift         # Zero-copy CVMetalTextureCache, 8/10-bit & scopes pass
    │   ├── Shaders.metal               # EIS/Zoom warp, bicubic, Log/Log 2, GDA, 3D LUT, assists
    │   ├── LogProfiles.swift           # Apple Log (Rec.2020) & Apple Log 2 (Apple Wide Gamut)
    │   ├── LUTParser.swift             # .cube parser (17/33/65-point)
    │   └── ScopesEngine.swift          # 320×240 Histogram / Waveform / RGB Parade
    ├── Recording/
    │   ├── VideoWriter.swift           # AVAssetWriter (H.264 / HEVC 8 & 10-bit) + metadata
    │   ├── ClipStore.swift             # Documents/Clips/CLIP_XXXX + Photos export
    │   └── AudioManager.swift          # All Mics Stereo, Polar Pattern, hot-plug & vDSP VU meter
    └── UI/
        ├── CameraHUDView.swift         # Blackmagic-inspired landscape HUD & right-side panels
        ├── MetalPreviewView.swift      # Event-driven scaled MTKView (360p/720p/1080p/MAX)
        ├── ScopesOverlayView.swift     # Scopes, EV Light Meter & Frame Guides
        ├── AudioMeterView.swift        # Stereo L/R Peak/RMS VU meter + ST/1CH badge
        ├── SettingsSheetView.swift     # 5-tab dark settings modal + version info
        └── MediaBrowserView.swift      # In-app clip player & .gcsv sharing
```

---

## Gyroflow & File Transfer Notes
- Video clips and `.gcsv` sidecars are stored together in **Files app → On My iPhone → OpenGateCam → Clips**.
- Exporting to **Photos** drops the `.gcsv` sidecar. Transfer raw files via **Files app / AirDrop / Cable** for Gyroflow workflows.
- Keep **`Live Gyro-EIS = Off`** when stabilizing clips in Gyroflow to avoid double-stabilization.
