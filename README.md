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

## Ringkasan

**OpenGateCam** adalah aplikasi kamera video iOS native yang dirancang khusus untuk memaksimalkan hardware **iPhone 11 Pro (A13 Bionic, RAM 4 GB)** tanpa mengorbankan stabilitas termal maupun RAM. Seluruh pemrosesan video dijalankan secara **single-pass** di GPU Metal (`CVMetalTextureCache` zero-copy), lalu di-build menjadi unsigned `.ipa` melalui **GitHub Actions + XcodeGen** tanpa perlu Mac lokal.

---

## Fitur Utama

### 1. Kamera, Lensa & Format Open Gate
- **4 Lensa Fisik Terpisah:** `13mm` Ultra Wide (`0.5x`), `26mm` Wide (`1x`), `52mm` Telephoto (`2x`), dan **Front Camera** (`23mm`, dengan opsi *Mirror Preview*).
- **Preset Open Gate 4:3 (`4032×3024` sensor readout):**
  - `4K Open Gate` (`4032×3024` / opsi `3840×2880`)
  - `3K Open Gate` (`3072×2304` / opsi `2880×2160` — *sweet spot* untuk EIS)
  - `2K Open Gate` (`2048×1536` / opsi `1920×1440`)
- **Format 16:9:** `4K UHD` (hingga 60 fps) & `1080p Full HD` (hingga 60/120/240 fps sesuai lensa).
- **All Unlocked Formats:** Membuka seluruh kombinasi resolusi & FPS yang diizinkan firmware A13.
- **Digital Zoom (`mm`) Terpisah dari Lensa Real:** Panel dual-column di sisi kanan — preset **`35mm`**, **`50mm`**, **`85mm`**, reset **`1×`**, animasi **Smooth Cubic-Bezier + interpolasi logaritmik** (ala kamera bawaan iPhone), tombol `-`/`+`, serta toggle **Slider Zoom Vertikal (`SLD`/`ON`)**.

### 2. Stabilisasi (Custom Gyro-EIS & Gyroflow `.gcsv` v1.3)
- **Live Still-Lock Adaptive Gyro-EIS (Metal Shader):**
  - Sampling CoreMotion `100 Hz` + SLERP + Homography warp (`Off` / `5%` / `10%` / `15%`).
  - **Still-Lock** kuat di semua level (`5%`, `10%`, `15%`) agar getaran mikro terkunci saat diam seperti tripod, lalu otomatis adaptif mengikuti *pan/tilt* cepat tanpa delay.
- **Pemisahan ISP Stabilization:** Native ISP stabilization otomatis terkunci `Off` di 4:3 Open Gate dan otomatis terbuka (`Standard` / `Cinematic` / `Cinematic Extended`) saat memakai format **16:9**.
- **Sidecar `.gcsv` v1.3 (Kompatibel Gyroflow):**
  - Sinkronisasi presisi ke **`CMClockGetHostTimeClock()`** menggunakan `CMSyncConvertTime` (memperbaiki drift antara Audio Hardware Clock & Host Clock).
  - Mode `Auto` / `Always On` / `Off`, auto-orientasi *Landscape Left/Right* (`yXZ` ↔ `YxZ`), kalibrasi readout time & direction per lensa.

### 3. Kontrol Manual, Fokus Pro & Slow Shutter
- **Exposure Manual:** Dial vertikal **ISO** dengan preset cepat (`50`–`3200`), **Shutter** terpadu (`1/4` – `1/8000` + `180°` Angle Lock), dan **EV Bias**.
- **Auto ISO & AWB Auto-Lock on Record:** Exposure dan/atau White Balance otomatis terkunci saat tombol **Record** ditekan agar tidak bergeser di tengah klip, lalu dilepas kembali saat **Stop**.
- **Menu WB Minimalis:** Preset **ikon saja** (`Shade`, `Cloudy`, `Daylight`, `Fluorescent`, `Tungsten`, `Warm`) dengan pop-up info 2 detik + panel **Tint** (`-150..+150`).
- **Slow Shutter Terpadu (`1/4` – `1/15`):** Otomatis aktif saat memilih speed lebih lambat dari FPS aktif (pilihan backend: *Native Step-Print* atau *Temporal Frame Blend* di GPU).
- **Fokus Pro & Hybrid Subject Tracking:**
  - **Focus Area:** `AUTO` (Wide), `CENTER` (Tengah), `TAP` (Spot), `MF` (Manual Focus slider + Peaking).
  - **Focus Range:** `ALL` / `NEAR` / `FAR` (`autoFocusRangeRestriction` resmi iOS).
  - **Hybrid Face + Object Tracking (Vision ANE):** Toggle **ON/OFF** — saat ON, tap subjek untuk melacak dengan `VNTrackObjectRequest (.accurate)` + Face Auto-Snap & *deadzone AF* anti-hunting; saat OFF menjadi Tap-to-Focus biasa (beban Vision `0%`).
  - **Smooth Cinema AF** (`isSmoothAutoFocusEnabled`).

### 4. Color Pipeline, Apple Log / Log 2 & 3D LUT
- **Color Profile:** `Rec.709 / Display P3`, **Apple Log (Rec.2020)**, dan **Apple Log 2 (Apple Wide Gamut)** resmi (matriks CIE 1931 `Display P3 → Apple Wide Gamut` tertanam langsung + slot override JSON opsional).
- **Gamma Display Assist (`GDA 709`):** Preview menampilkan warna Rec.709 natural saat merekam Log bersih (bisa ON/OFF di Settings maupun tombol cepat HUD).
- **3D LUT `.cube` (17 / 33 / 65-point):** Import dari Files app dengan mode `Preview Only` (file rekaman tetap Log bersih) atau `Burn-In`.

### 5. Codec, Metadata PC & Audio Multi-Mic Stereo
- **Container & Codec:** `.mov` / `.mp4` — **H.264**, **HEVC 8-bit**, dan **HEVC 10-bit (`Main10` x420 zero-copy)**.
- **Bitrate & GOP:** `15–150 Mbps` + GOP `1 (All-I)` / `12` / `24` / `30`.
- **Metadata Lengkap (Windows Properties / MediaInfo / QuickTime / Resolve):** Menyimpan detail Codec, Bitrate, GOP, Color Space, Gamma/Log Profile, LUT, Lensa, Resolusi/FPS, ISO/Shutter/WB/Tint, EIS, GCSV, dan Mic ke atom `quickTimeUserData` / `quickTimeMetadata` (`.mov`) dan `iTunes` (`.mp4`).
- **Audio Multi-Mic Stereo & Eksternal:**
  - Mode **`All Built-In Mics (Auto Stereo / Omni)`** dengan `setPreferredInputNumberOfChannels(2)`, pemilihan `dataSource`, **Polar Pattern** (`Stereo` / `Omni` / `Cardioid` / `Subcardioid`), dan badge live **`ST`** / **`1CH`**.
  - Support mic Lightning / USB / Bluetooth + *hot-plug protection* otomatis + **Stereo Peak/RMS VU Meter** (`vDSP`).

### 6. UI Blackmagic-Inspired, Monitoring & Auto-Save Settings
- **Layout HUD Landscape:** Semua panel kontrol muncul rapi di **sisi kanan** viewfinder dengan highlight biru aktif.
- **Viewfinder Resolution Cap:** Pilih `360p` / `720p` / `1080p` / `MAX` + *event-driven rendering* agar preview mulus dan suhu A13 tetap dingin.
- **Monitoring:** **EV Light Meter (`-3..0..+3 EV`)**, **Histogram / Waveform / RGB Parade** (`320×240`, toggle ON/OFF terpisah), **Zebra**, **Focus Peaking**, **False Color**, **Frame Guides** (`3×3`, `2.39:1`, `16:9`, `1:1`, `9:16`), **Thermal Badge** (`COOL`/`WARM`/`HOT`/`CRIT`).
- **In-App Media Browser:** Putar klip, share video & `.gcsv`, ekspor ke Photos, atau hapus langsung dari `Documents/Clips/`.
- **Auto-Save All Settings:** Seluruh konfigurasi kamera & UI otomatis tersimpan (`UserDefaults`) dan tidak reset saat aplikasi ditutup.

---

## Cara Download & Install `.ipa` (Tanpa Mac)

1. Buka tab **[Actions](../../actions)** di repositori ini.
2. Pilih workflow **`Build iOS IPA`** terbaru yang berstatus hijau (Success).
3. Unduh artefak **`OpenGateCam-IPA`**, lalu ekstrak file `OpenGateCam.ipa`.
4. Sideload ke iPhone 11 Pro menggunakan **SideStore**, **AltStore**, atau **LiveContainer**.

---

## Struktur Repositori

```text
OpenGateCam/
├── project.yml                         # Konfigurasi XcodeGen (iOS 17.0+, Swift 5.9)
├── SPEC.md                             # Master technical specification
├── .github/workflows/build.yml         # CI build unsigned .ipa (macos-15)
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
    │   ├── VideoWriter.swift           # AVAssetWriter (H.264 / HEVC 8 & 10-bit) + PC metadata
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

## Catatan Penggunaan Gyroflow & Transfer File
- Klip video dan sidecar `.gcsv` tersimpan berdampingan di **Files app → On My iPhone → OpenGateCam → Clips**.
- Ekspor lewat **Photos** hanya menyalin video tanpa file `.gcsv`. Untuk workflow Gyroflow, transfer file mentah melalui **Files app / AirDrop / Kabel**.
- Gunakan **`Live Gyro-EIS = Off`** saat berencana menstabilkan klip di Gyroflow (hindari *double-stabilization*).
