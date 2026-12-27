# Master Specification: `OpenGateCam` (iPhone 11 Pro Edition)

## 1. Ringkasan Target & Batas Hardware (Wajib Dipatuhi)

| Parameter | Spesifikasi iPhone 11 Pro | Aturan Implementasi |
| :--- | :--- | :--- |
| **Chip & RAM** | A13 Bionic, RAM 4 GB | Wajib *single-pass* Metal & *zero-copy* `CVMetalTextureCache`. Dilarang menyimpan ring buffer frame 4K `RGBA16F` di RAM. |
| **Deployment Target** | iOS 17.0+, Swift 5.9, Landscape only | Gunakan `videoRotationAngle` (API iOS 17), bukan `videoOrientation` yang sudah deprecated. |
| **Lensa Fisik** | `0.5x` Ultra Wide (f/2.4, fixed focus, no OIS), `1x` Wide (f/1.8, OIS), `2x` Telephoto (f/2.0, OIS) | Pakai device fisik terpisah (`builtInUltraWideCamera`, `builtInWideAngleCamera`, `builtInTelephotoCamera`) agar format Open Gate & manual control terbuka penuh. Jangan pakai virtual multi-cam. |
| **Readout Sensor** | 8-bit (`420v` / `420f`), gamut maksimal **Display P3 D65** | Tidak ada RAW Bayer, 10-bit HDR, atau Apple Log hardware dari ISP A13. Simulasi Log dikerjakan di shader GPU lalu dibungkus ke kontainer **HEVC 10-bit (`Main10`)**. |
| **Open Gate (4:3)** | Sensor penuh `4032 × 3024` (umumnya maks 24–30 fps) | `format.isVideoStabilizationModeSupported(...)` bernilai `false` di 4:3 penuh. Wajib kunci `preferredVideoStabilizationMode = .off` dan stabilisasi memakai **Modul 2 (Custom Gyro-EIS)**. |
| **Codec Hardware** | H.264 & HEVC (8-bit / 10-bit) | ProRes hardware tidak ada di A13. Jangan tampilkan ProRes di UI; sediakan H.264 & HEVC via `AVAssetWriter`. |
| **Audio & Port** | Lightning | Mic eksternal non-Bluetooth masuk via adapter Lightning-to-3.5mm / Lightning-to-USB dan terbaca oleh `AVAudioSession`. |

---

## 2. Arsitektur Folder Repositori

```text
OpenGateCam/
├── SPEC.md
├── project.yml
├── .github/
│   └── workflows/
│       └── build.yml
└── OpenGateCam/
    ├── Info.plist
    ├── App/
    │   ├── OpenGateCamApp.swift
    │   └── AppState.swift              # Single source of truth (UI <-> Engine)
    ├── Camera/
    │   ├── CameraEngine.swift          # AVCaptureSession, lens switching, device lifecycle
    │   ├── FormatCatalog.swift         # Enumerasi dinamis semua format/FPS + filter 4:3
    │   └── ManualControls.swift        # ISO, Shutter, Slow Shutter, WB Kelvin/Tint, Focus
    ├── Motion/
    │   ├── GyroEISController.swift     # CoreMotion 100 Hz, SLERP smoothing, homography
    │   └── GCSVLogger.swift            # Sidecar logger .gcsv v1.3 (kompatibel Gyroflow)
    ├── Render/
    │   ├── MetalPipeline.swift         # CVMetalTextureCache, single-pass render, buffer pool
    │   ├── Shaders.metal               # Warp EIS, Bicubic scale, Log, 3D LUT, assist overlays
    │   ├── LUTParser.swift             # Parser .cube (17/33/65-point) ke MTLTexture 3D
    │   ├── LogProfiles.swift           # Konstanta OETF & matriks gamut (pluggable)
    │   └── ScopesEngine.swift          # Histogram / Waveform / RGB Parade (320×240)
    ├── Recording/
    │   ├── VideoWriter.swift           # AVAssetWriter (H.264 / HEVC 8/10-bit, bitrate custom)
    │   ├── ClipStore.swift             # Penamaan CLIP_XXXX + Documents/Clips/ + Photos export
    │   └── AudioManager.swift          # AVAudioSession route switch + vDSP RMS/Peak dBFS
    └── UI/
        ├── CameraHUDView.swift         # Landscape HUD ala Blackmagic Camera
        ├── MetalPreviewView.swift      # MTKView wrapper
        ├── ScopesOverlayView.swift     # Display scopes & frame guides
        ├── AudioMeterView.swift        # Stereo Peak/RMS bar + clip alert + mic badge
        └── SettingsSheetView.swift     # Dark modal 5 tab
```

### Alur Data Pipeline (End-to-End)

1. **`AVCaptureDevice` (4:3 `4032×3024`, P3 D65, Manual ISO/Shutter/WB, ISP Stab OFF)** mengalirkan video ke `AVCaptureVideoDataOutput` dan audio ke `AVCaptureAudioDataOutput` secara paralel.
2. **`CMMotionManager` (100 Hz)** memompakan data orientasi (`quaternion`), `rotationRate`, dan akselerasi total ke ring buffer bersama (`timestamp` host clock).
3. **Cabang Real-Time EIS (`GyroEISController`)** menginterpolasi quaternion tepat di timestamp tiap frame (`SLERP`), menghitung matriks homography kompensasi `H`, dan mengirimkannya ke GPU.
4. **Cabang `MetalPipeline` (Single-Pass)** memproses: *Gyro-EIS warp* → *Bicubic downscale (4K / 3K / 2K)* → *Slow Shutter temporal blend (opsional)* → *Linearize → Gamut Matrix → Software Log Curve* → *3D LUT `.cube`*.
5. **Split Output:**
   * **Record Path:** tulis frame bersih (atau *burn-in* LUT jika dipilih) ke `AVAssetWriterInputPixelBufferAdaptor` → simpan sebagai `Documents/Clips/CLIP_XXXX.mov` (atau `.mp4`).
   * **Preview Path (`MTKView`):** tambahkan *overlay assist* (Zebra, Focus Peaking, False Color, Frame Guides) **khusus layar**, tidak pernah masuk file rekaman.
   * **Scopes Path (`ScopesEngine`):** downscale ke `320×240` di 15–20 Hz untuk Histogram, Waveform, dan RGB Parade.
6. **Sidecar & Audio Path:** `AudioManager` menghitung VU meter stereo via `vDSP` lalu mengirim audio ke `AVAssetWriter`, sementara `GCSVLogger` menulis `CLIP_XXXX.gcsv` secara asynchronous.

---

## 3. Spesifikasi Open Gate, Resolusi & All Unlocked Formats

`FormatCatalog.swift` memindai seluruh `device.formats` menggunakan `CMVideoFormatDescriptionGetDimensions`. Format diklasifikasikan sebagai **Open Gate 4:3** apabila selisih rasio `abs((width / height) - (4.0 / 3.0))` kurang dari `0.01`, dengan prioritas format *unbinned* paling besar (`4032×3024`).

| Preset UI | Dimensi Output `AVAssetWriter` | Sumber Capture | Karakteristik di iPhone 11 Pro |
| :--- | :--- | :--- | :--- |
| **4K Open Gate** | `4032 × 3024` (Native) / opsi `3840 × 2880` | `4032 × 3024` | Ketajaman maksimal; beban panas paling tinggi saat Scopes + LUT + bitrate tinggi menyala bersamaan. |
| **3K Open Gate** | `3072 × 2304` (opsi `2880 × 2160`) | `4032 × 3024` | ***Sweet spot* Modul 2:** bahkan pada crop EIS terkuat (15%), resolusi sumber tetap di atas 3K (tanpa upscaling). |
| **2K Open Gate** | `2048 × 1536` (opsi `1920 × 1440`) | `4032 × 3024` | Paling dingin untuk durasi panjang dan paling aman untuk *slow shutter* temporal blending. |
| **All Unlocked** | Sesuai dimensi native format ISP terpilih | Semua `device.formats` | Membuka seluruh kombinasi resolusi & FPS (`videoSupportedFrameRateRanges`) yang diizinkan firmware A13 (termasuk 16:9 60 fps / 120 fps / 240 fps jika tersedia). |

---

## 4. Modul 2: Custom App Gyro-EIS & Pemisahan Stabilisasi

### 4.1 Preset UI Stabilisasi (Terpisah & Aman)
* **Custom Gyro-EIS (Utama — aktif di Open Gate 4K/3K/2K maupun format lain):**
  * `Off`: crop `0%` (`uvScale = 1.00`) → piksel aktif sumber `4032 × 3024`.
  * `Light`: crop `5%` (`uvScale = 0.95`, margin 2.5% per sisi) → piksel aktif sumber `3830 × 2873` (`alpha = 0.22`).
  * `Medium`: crop `10%` (`uvScale = 0.90`, margin 5.0% per sisi) → piksel aktif sumber `3629 × 2722` (`alpha = 0.14`).
  * `Strong`: crop `15%` (`uvScale = 0.85`, margin 7.5% per sisi) → piksel aktif sumber `3427 × 2570` (`alpha = 0.08`).
  * *Bukti matematis:* Di **3K (`3072×2304`)** dan **2K (`2048×1536`)**, seluruh level crop (`5%`–`15%`) tidak pernah menurunkan detail karena area sumber yang di-warp masih jauh melampaui ukuran output.
* **Apple Native ISP Stabilization (Fallback opsional):**
  * Otomatis terkunci di `Off (Open Gate)` ketika rasio 4:3 dipilih agar sesi `AVCaptureSession` tidak *crash*.
  * Otomatis terbuka (`Off`, `Standard`, `Cinematic`, `Cinematic Extended` sesuai `isVideoStabilizationModeSupported`) hanya saat pengguna berpindah ke format **16:9** dari *All Unlocked*.

### 4.2 Algoritma `GyroEISController.swift`
1. **Sampling 100 Hz:** `CMMotionManager` dengan `deviceMotionUpdateInterval = 0.01`, reference frame `.xArbitraryZVertical`, berjalan di `OperationQueue` khusus.
2. **Ring Buffer & Time Sync:** Simpan minimal 256 entri `(timestamp, quaternion, rotationRate, totalAccel)`. Karena `CMDeviceMotion.timestamp` dan `CMSampleBufferGetPresentationTimeStamp` berbagi host clock (`CMClockGetHostTimeClock()`), cari dua sampel terdekat lalu lakukan `simd_slerp` tepat pada PTS tiap frame video.
3. **Low-Pass Orientation Filter:**
   * `qSmooth = simd_slerp(qSmooth, qRaw, alpha)` (target arah kamera yang disengaja).
   * `qComp = simd_inverse(qSmooth) * qRaw` (koreksi guncangan tangan).
   * Sediakan konfigurasi `axisSignConfig` (pemetaan X/Y/Z dan tanda +/-) terpisah untuk *Landscape Left* dan *Landscape Right* agar mudah dikalibrasi saat uji perangkat asli.
4. **Anti-Black-Border Clamp:** Konversi `qComp` ke sudut Euler `(pitch, yaw, roll)` dan batasi amplitudo rotasinya secara proporsional terhadap `uvScale` dan `activeFormat.videoFieldOfView` agar koordinat UV hasil proyeksi selalu berada di rentang `[0.0, 1.0]`.
5. **Matriks Homography $H$:**
   * Ambil intrinsik $K$ dari `connection.isCameraIntrinsicMatrixDeliveryEnabled` (jika didukung format) atau estimasi dari horizontal FOV: $f_x = f_y = (w / 2) / \tan(\text{fovRad} / 2)$.
   * Normalisasi `float3x3 H = K * R_comp * inverse(K)` ke ruang UV `[0, 1]` dan kirim ke shader Metal.

---

## 5. Sidecar Capture `.gcsv` (Standar Gyroflow v1.3)

### 5.1 Mode Kerja (Anti Double-Stabilization)

| Mode `.gcsv` | Perilaku | Kapan Dipakai |
| :--- | :--- | :--- |
| **Auto (Default)** | Rekam `.gcsv` saat `Live Gyro-EIS = Off`; otomatis nonaktif saat `Live Gyro-EIS = Light/Medium/Strong`. | Alur harian teraman: pilih stabilisasi real-time di HP **atau** post-stabilization presisi di Gyroflow. |
| **Always On** | Tetap rekam `.gcsv` walau Live Gyro-EIS aktif (muncul warning HUD & tag `LIVE_EIS_ACTIVE` di baris `note`). | Untuk perbandingan performa atau debugging. |
| **Off** | Nonaktifkan penulisan `.gcsv`. | Hemat I/O disk saat tidak butuh Gyroflow. |

### 5.2 Format File & Sinkronisasi (`GCSVLogger.swift`)
* **Pre-roll & Post-roll:** Ambil sampel IMU dari **200 ms sebelum `firstFramePTS`** (diambil dari ring buffer) dan lanjutkan perekaman **200 ms setelah frame video terakhir** masuk ke `AVAssetWriter` sebelum menutup file, supaya frame ujung di Gyroflow tidak kehilangan data gerak.
* **Konversi Data Fixed-Point:**
  * `t`: `Int64((motion.timestamp - firstFramePTS) * 1_000_000.0)` (`tscale = 0.000001`).
  * `gx, gy, gz`: `Int((rotationRate.{x,y,z}) * 100_000.0)` dari radian/detik (`gscale = 0.00001`).
  * `ax, ay, az`: `Int((gravity.{x,y,z} + userAcceleration.{x,y,z}) * 100_000.0)` dalam satuan **g** (`ascale = 0.00001`).
* **Contoh Header & Baris Data:**

```text
GYROFLOW IMU LOG
version,1.3
id,OpenGateCam
orientation,YxZ
note,iPhone 11 Pro Open Gate
fwversion,iOS
timestamp,1766801880
vendor,Apple
videofilename,CLIP_0001.mov
lens_info,wide
frame_readout_time,10.5
frame_readout_direction,2
tscale,0.000001
gscale,0.00001
ascale,0.00001
t,gx,gy,gz,ax,ay,az
-190000,14,-32,5,120,-210,98400
0,22,-25,9,110,-198,98510
```

* **Kalibrasi Sensor per Lensa (disimpan di `UserDefaults`):**
  * `frame_readout_time` (`0.0 – 30.0 ms`, default awal `10.5 ms`, terpisah untuk `0.5x`, `1x`, `2x`).
  * `frame_readout_direction`: `0` (Top-Bottom), `1` (Bottom-Top), `2` (Left-Right), `3` (Right-Left) — karena sensor portrait iPhone diputar ke landscape, default landscape mulai dari `2`/`3`.
  * `orientation`: default `YxZ` dengan preset dropdown (`YxZ`, `XYZ`, atau custom string).
* **Penulisan Non-Blocking:** Kumpulkan baris CSV di memori lalu *flush* tiap ~1 detik lewat `DispatchQueue(label: "gcsv.writer", qos: .utility)`. Dilarang menulis disk langsung di callback `CoreMotion`.
* **Penyimpanan Berdampingan:** Simpan `CLIP_0001.mov` dan `CLIP_0001.gcsv` bersama-sama di `Documents/Clips/` (`UIFileSharingEnabled = true` & `LSSupportsOpeningDocumentsInPlace = true`). Beri catatan pada UI ekspor Photos bahwa **ekspor via Photos akan membuang `.gcsv`**; transfer file mentah wajib lewat **Files app / AirDrop / Kabel**.

---

## 6. Manual Controls, Slow Shutter & Pipeline Warna (Log + `.cube` LUT)

### 6.1 Kontrol Manual & Slow Shutter (`ManualControls.swift`)
* **ISO & Shutter Speed:** Kunci via `setExposureModeCustom(duration:iso:)` dalam rentang `format.minISO ... format.maxISO` dan `format.minExposureDuration ... format.maxExposureDuration`.
* **White Balance:** Konversi **Kelvin (`2000K – 10000K`) + Tint (`-150 ... +150`)** memakai `deviceWhiteBalanceGains(for:)`. **Wajib clamp** masing-masing channel R/G/B ke rentang `1.0 ... device.maxWhiteBalanceGain` sebelum memanggil `setWhiteBalanceModeLocked`.
* **Manual Focus:** `setFocusModeLocked(lensPosition:)` (`0.0 ... 1.0`). Nonaktifkan kontrol slider secara otomatis saat lensa `0.5x` aktif (fixed focus).
* **Slow Shutter (2 Mode):**
  1. **Native Step-Print:** Turunkan FPS target melalui `activeVideoMinFrameDuration` / `activeVideoMaxFrameDuration` sampai batas terendah `videoSupportedFrameRateRanges` agar waktu rana sensor benar-benar memanjang secara fisik.
  2. **Temporal Frame Blending (Motion Blur Halus):** Rekam tetap di 24/30 fps, simpan ring buffer tekstur berukuran **target output** (direkomendasikan 2K/3K untuk hemat RAM 4 GB) sebanyak `N = 2 ... 12` frame, lalu hitung rata-rata *weighted blend* di GPU sebelum tahap Log/LUT.

### 6.2 Apple Log Simulation & `.cube` 3D LUT
1. **Persiapan ISP:** Set `device.activeColorSpace = .P3_D65`, `automaticallyAdjustsVideoHDREnabled = false`, `isVideoHDREnabled = false`, dan `isGlobalToneMappingEnabled = false` (jika `isGlobalToneMappingSupported` bernilai `true`).
2. **Linearisasi & Gamut Matrix:**
   * Periksa attachment `kCVImageBufferTransferFunctionKey` pada `CMSampleBuffer` (Rec.709 / sRGB) agar kurva inverse linearization tepat.
   * Hitung matriks `3×3` `Display P3 → Target Gamut` di Swift dari koordinat kromatisitas CIE 1931 D65 `(0.3127, 0.3290)`:
     * Display P3: `R(0.680, 0.320) G(0.265, 0.690) B(0.150, 0.060)`
     * Rec.2020: `R(0.708, 0.292) G(0.170, 0.797) B(0.131, 0.046)`
3. **Kurva Log Pluggable (`LogProfiles.swift`):**
   * **Profil Default Siap Pakai (`Apple Log Gen 1` — konstanta publik resmi):**
     `R0 = -0.05641088`, `Rt = 0.01`, `c = 47.28711236`, `beta = 0.00964052`, `gamma = 0.08550479`, `delta = 0.69336945`.
   * **Slot `Apple Log 2 Simulation`:** Gunakan struct/JSON `LogProfileConstants` yang dapat diganti tanpa mengubah shader. **Jangan mengarang konstanta Apple Log 2 yang tidak resmi**—sediakan importer JSON / field konstanta supaya angka resmi dari dokumen developer Apple bisa langsung dimasukkan kapan saja.
   * **Packaging:** Encode hasil software Log ke **HEVC 10-bit (`Main10`)** dengan pixel buffer `kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange` (`x420`, nilai 10-bit digeser ke 6 bit atas dalam `r16Unorm`/`rg16Unorm`) agar tidak menambah *banding* kompresi saat di-grade di DaVinci Resolve. Tambahkan metadata `AVVideoColorPropertiesKey` sesuai pilihan pengguna (`Rec.709` netral untuk CST manual, atau `ITU_R_2020` untuk profil gamut Rec.2020).
4. **Parser `.cube` (`LUTParser.swift`):**
   * Mendukung `LUT_3D_SIZE` `17`, `33`, dan `65` + `DOMAIN_MIN` / `DOMAIN_MAX`.
   * Urutan baris `.cube`: indeks **R berubah paling cepat**, diikuti G, lalu B → mapping ke `(x=R, y=G, z=B)` pada `MTLTexture` `.type3D` (`.rgba16Float`) dengan filter trilinear `.clampToEdge`.
   * Gunakan koreksi **half-texel offset** di shader supaya sampel ujung tidak melenceng.
   * Sediakan 2 mode: **`Preview Only`** (output file tetap Log bersih) dan **`Burn-In`** (LUT ditanam ke video rekaman).

### 6.3 Referensi Inti `Shaders.metal`

```metal
#include <metal_stdlib>
using namespace metal;

struct LogConstants {
    float R0;
    float Rt;
    float c;
    float beta;
    float gamma;
    float delta;
};

struct PipelineUniforms {
    float3x3 homography;     // K * R_comp * inverse(K) in normalized UV [0..1]
    float uvScale;           // 1.00 (Off), 0.95 (Light), 0.90 (Medium), 0.85 (Strong)
    float3x3 gamutMatrix;    // Linear Display P3 -> Target Log Gamut
    LogConstants logParams;
    uint enableLog;
    uint enableLUT;
    uint lutSize;
};

inline float2 warpEISUV(float2 uv, constant PipelineUniforms& u) {
    float2 centered = (uv - 0.5f) * u.uvScale + 0.5f;
    float3 proj = u.homography * float3(centered, 1.0f);
    float2 warped = proj.xy / max(proj.z, 1e-5f);
    return clamp(warped, float2(0.0f), float2(1.0f));
}

inline float encodeLogChannel(float R, LogConstants p) {
    if (R >= p.Rt) {
        return p.gamma * log2(R + p.beta) + p.delta;
    } else if (R >= p.R0) {
        float d = R - p.R0;
        return p.c * d * d;
    }
    return 0.0f;
}

inline float3 applyLUT3D(float3 rgb, texture3d<float, access::sample> lutTex, uint size) {
    constexpr sampler trilinear(coord::normalized, address::clamp_to_edge, filter::linear);
    float s = float(size);
    float3 uvw = clamp(rgb, 0.0f, 1.0f) * ((s - 1.0f) / s) + (0.5f / s);
    return lutTex.sample(trilinear, uvw).rgb;
}
```

---

## 7. Codec, Bitrate, Audio Eksternal & UI Ala Blackmagic Camera

### 7.1 `VideoWriter.swift` (Codec & Bitrate)
* **Kontainer:** `.mov` (default) atau `.mp4`.
* **Codec:** `H.264`, `HEVC 8-bit`, `HEVC 10-bit (Main10)` (`kVTProfileLevel_HEVC_Main10_AutoLevel`).
* **Bitrate Control:** Preset & slider `15 Mbps` sampai `150 Mbps` via `AVVideoAverageBitRateKey` + opsi `AVVideoMaxKeyFrameIntervalKey` (GOP length: `1`, `12`, `24`, `30`).
* **Buffer Reuse:** Wajib gunakan `AVAssetWriterInputPixelBufferAdaptor` dengan `CVPixelBufferPool` agar tidak mengalokasikan buffer baru di setiap frame.

### 7.2 `AudioManager.swift` (External Mic + VU Meter)
* **Wajib set:** `captureSession.automaticallyConfiguresApplicationAudioSession = false` agar `AVCaptureSession` tidak menimpa pilihan mic eksternal saat `startRunning()`.
* **Konfigurasi Session:** `AVAudioSession` kategori `.playAndRecord`, mode `.videoRecording`, opsi `[.allowBluetooth, .defaultToSpeaker]` (aman untuk target iOS 17).
* **Route Picker:** Baca dinamis `availableInputs` (Built-In Mic + pilihan `dataSources` Depan/Belakang/Bawah & polar pattern jika tersedia, mic Lightning/USB, serta mic Bluetooth) lalu terapkan dengan `setPreferredInput(_:)`.
* **Hot-Plug Protection:** Dengarkan `AVAudioSession.routeChangeNotification`. Jika mic eksternal tercabut, otomatis *fallback* ke mic internal dan tampilkan banner peringatan merah di HUD tanpa menghentikan rekaman.
* **VU Meter Stereo (`vDSP`):** Deteksi format PCM (`Int16` vs `Float32`) dari `CMSampleBuffer`, de-interleave jika stereo interleaved, lalu hitung **RMS** (`vDSP_rmsqv`) dan **Peak** (`vDSP_maxmgv`) → konversi ke dBFS (`20 * log10f(max(val, 1e-6f))`). Tampilkan indikator *clipping* merah jika puncak mendekati `0 dBFS`.

### 7.3 Layout HUD Landscape (`CameraHUDView.swift`)
* **Top Bar:** Switch lensa (`0.5x` / `1x` / `2x`) | Preset (`4K/3K/2K OG` atau custom) | **FPS** | **Shutter** (`1/48` atau Slow `1/4`) | **ISO** | **WB / Tint** | **EIS Badge** (`EIS: 10%`) | **GCSV Badge** (`READY` putih / `REC` merah / sembunyi) | Baterai, sisa durasi rekam (dihitung dari `volumeAvailableCapacityForImportantUsageKey` dibagi bitrate aktif), & indikator warna **`thermalState`** (Hijau/Kuning/Oranye/Merah).
* **Right Rail:** Tombol Record besar + timer + dropped-frame counter, AE/AF/WB Lock, toggle cepat `LUT`, `Peak`, `Zebra`, `False Color`, `Guides`, dan tombol **Settings**.
* **Bottom Bar:** Nama mic aktif (misal `USB Mic` / `Built-In Bottom`) + **stereo Peak/RMS VU meter**, nama clip selanjutnya (`CLIP_0001`), dan **Scopes minimap** (Histogram / Waveform / RGB Parade).
* **Settings Sheet (Dark Modal, 5 Tab):**
  1. `Record & Format`: Preset Open Gate (`4K`/`3K`/`2K`), *All Unlocked*, Container (`.mov`/`.mp4`), Codec, Bitrate, GOP, Auto-export Photos toggle.
  2. `Stabilization`: Custom Gyro-EIS (`Off`/`5%`/`10%`/`15%`), Native ISP fallback (terkunci di 4:3), Gyroflow `.gcsv` (`Auto`/`Always`/`Off`), Readout Time (ms) per lensa, Readout Direction, IMU Orientation, & Axis Sign Calibration.
  3. `Color & LUT`: Profile (`Rec.709`, `Apple Log Gen 1`, `Apple Log 2 Slot` + import JSON), Import `.cube` via Files app, Mode (`Preview Only` / `Burn-In`).
  4. `Audio`: Input Route Selector, Data Source / Polar Pattern, Sample Rate (`48 kHz`), Gain/Level Trim.
  5. `Monitor & Safety`: Scopes toggle & tipe, Zebra threshold (%), Focus Peaking color, Frame Guides (`2.39:1`, `16:9`, `1:1`, `9:16`), & *Record Priority* (thermal auto-throttle).

### 7.4 Guardrail Performa & Thermal (A13 4GB)
* **Scopes Resolution Cap:** `ScopesEngine.swift` memproses tekstur `320×240` di `15–20 Hz` (tidak pernah pada frame 4K penuh).
* **Thermal Auto-Throttle (`Record Priority`):** Saat `ProcessInfo.processInfo.thermalState` mencapai `.serious` atau `.critical`, otomatis matikan Waveform/Parade dan turunkan refresh `MTKView` preview ke 30 fps (atau 24 fps) sambil memprioritaskan encoder `AVAssetWriter` tanpa frame drop.
* **Memory Cleanup:** Flush `CVMetalTextureCache` secara berkala setiap beberapa frame dan pastikan `autoreleasepool` membungkus loop pemrosesan video di background queue.

---

## 8. Setup Build Tanpa Mac (`Info.plist`, `project.yml`, GitHub Actions)

### 8.1 `OpenGateCam/Info.plist`
```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDisplayName</key>
    <string>OpenGateCam</string>
    <key>CFBundleExecutable</key>
    <string>$(EXECUTABLE_NAME)</string>
    <key>CFBundleIdentifier</key>
    <string>$(PRODUCT_BUNDLE_IDENTIFIER)</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>NSCameraUsageDescription</key>
    <string>Diperlukan untuk merekam video Open Gate manual.</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>Diperlukan untuk merekam audio internal dan eksternal.</string>
    <key>NSMotionUsageDescription</key>
    <string>Diperlukan untuk Custom Gyro-EIS dan log stabilisasi .gcsv.</string>
    <key>NSPhotoLibraryUsageDescription</key>
    <string>Diperlukan untuk menyimpan hasil rekaman ke Photos.</string>
    <key>NSPhotoLibraryAddUsageDescription</key>
    <string>Diperlukan untuk mengekspor video ke galeri.</string>
    <key>UIFileSharingEnabled</key>
    <true/>
    <key>LSSupportsOpeningDocumentsInPlace</key>
    <true/>
    <key>UIRequiresFullScreen</key>
    <true/>
    <key>UISupportedInterfaceOrientations</key>
    <array>
        <string>UIInterfaceOrientationLandscapeLeft</string>
        <string>UIInterfaceOrientationLandscapeRight</string>
    </array>
    <key>UIRequiredDeviceCapabilities</key>
    <array>
        <string>arm64</string>
        <string>metal</string>
    </array>
</dict>
</plist>
```

### 8.2 `project.yml` (XcodeGen)
```yaml
name: OpenGateCam
options:
  bundleIdPrefix: com.opengatecam
  deploymentTarget:
    iOS: "17.0"
settings:
  base:
    SWIFT_VERSION: "5.9"
    IPHONEOS_DEPLOYMENT_TARGET: "17.0"
    ENABLE_BITCODE: NO
    TARGETED_DEVICE_FAMILY: "1"
targets:
  OpenGateCam:
    type: application
    platform: iOS
    sources:
      - path: OpenGateCam
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: com.opengatecam.app
        INFOPLIST_FILE: OpenGateCam/Info.plist
        GENERATE_INFOPLIST_FILE: NO
        CODE_SIGN_STYLE: Manual
        CODE_SIGNING_ALLOWED: NO
        CODE_SIGNING_REQUIRED: NO
```

### 8.3 `.github/workflows/build.yml` (Unsigned `.ipa`)
```yaml
name: Build iOS IPA

on:
  push:
    branches: [ main ]
  workflow_dispatch:

jobs:
  build:
    runs-on: macos-latest
    steps:
      - uses: actions/checkout@v4

      - name: Install XcodeGen
        run: brew install xcodegen

      - name: Generate Xcode Project
        run: xcodegen generate

      - name: Build Unsigned App
        run: |
          xcodebuild \
            -project OpenGateCam.xcodeproj \
            -scheme OpenGateCam \
            -configuration Release \
            -sdk iphoneos \
            -derivedDataPath build \
            CODE_SIGN_ALLOWED=NO \
            CODE_SIGNING_REQUIRED=NO \
            CODE_SIGN_IDENTITY="" \
            build

      - name: Package IPA
        run: |
          mkdir -p Payload
          cp -r build/Build/Products/Release-iphoneos/OpenGateCam.app Payload/
          zip -r OpenGateCam.ipa Payload

      - name: Upload IPA Artifact
        uses: actions/upload-artifact@v4
        with:
          name: OpenGateCam-IPA
          path: OpenGateCam.ipa
```

*(Unduh artefak `OpenGateCam.ipa` dari tab **Actions** di GitHub, lalu sideload ke iPhone 11 Pro lewat **SideStore, AltStore, atau LiveContainer**.)*

---

## 9. Roadmap 5 Fase & Checklist Kalibrasi Perangkat Asli

Kerjakan per fase dan pastikan GitHub Actions hijau sebelum lanjut ke fase berikutnya:

1. **Fase 1 — Skeleton & Capture Dasar:** `project.yml`, `build.yml`, `Info.plist`, `AppState`, `CameraEngine`, `FormatCatalog` (filter 4:3 + *All Unlocked*), `MetalPreviewView`, `ClipStore`, dan `VideoWriter` dasar (Open Gate 4K/3K/2K).
   * *Lulus uji:* `.ipa` terpasang di iPhone 11 Pro, bisa switch `0.5x/1x/2x`, dan merekam `.mov` 4:3 tanpa *crash*.
2. **Fase 2 — Modul 2 (`Gyro-EIS`) + Sidecar `.gcsv`:** `GyroEISController`, shader homography warp + crop `Off/5%/10%/15%`, `GCSVLogger` v1.3 (`Auto`/`Always`/`Off`, pre/post-roll 200 ms), plus menu kalibrasi axis & readout time.
   * *Lulus uji:* Gerak pan/tilt/roll terkoreksi ke arah benar (tidak terbalik), tidak ada border hitam, dan file `CLIP_XXXX.gcsv` terbaca sinkron otomatis saat `CLIP_XXXX.mov` diseret ke Gyroflow.
3. **Fase 3 — Manual Control, Slow Shutter, Codec & Audio:** `ManualControls` (ISO, Shutter, WB Kelvin/Tint, Focus, Slow Shutter 2 mode), `VideoWriter` lengkap (H.264/HEVC 8/10-bit, bitrate 15–150 Mbps, GOP), `AudioManager` (`automaticallyConfiguresApplicationAudioSession = false`, route picker, hot-plug fallback, `vDSP` VU meter).
   * *Lulus uji:* Cabut mic eksternal saat sedang merekam tidak menghentikan video; slow shutter mode 1 & 2 berfungsi sesuai ekspektasi.
4. **Fase 4 — Color Pipeline (Log + `.cube` LUT):** `LogProfiles` (Apple Log Gen 1 default + slot JSON Apple Log 2), `LUTParser` (17/33/65-point), mode `Preview Only` vs `Burn-In`, dan metadata `AVVideoColorPropertiesKey`.
   * *Lulus uji:* Klip Log + LUT `Preview Only` mendarat bersih di DaVinci Resolve (CST ke Rec.709 terlihat akurat tanpa clipping aneh atau banding berlebihan).
5. **Fase 5 — Blackmagic HUD, Scopes & Thermal Hardening:** `CameraHUDView` lengkap, `ScopesEngine` (`320×240`), Zebra/Peaking/False Color/Frame Guides, `thermalState` auto-throttle.
   * *Lulus uji:* Tes rekam **10–15 menit** di **3K Open Gate** + EIS 10% + LUT preview tanpa *crash* RAM atau frame drop fatal.

### Checklist Kalibrasi Pertama di iPhone 11 Pro
* **Tes Axis EIS:** Rekam sambil mengayunkan HP kiri-kanan (yaw) dan atas-bawah (pitch) pelan. Jika guncangan malah *bertambah* 2x lipat, balik tanda sumbu di `axisSignConfig` (`Landscape Left` dan `Landscape Right` diuji terpisah).
* **Tes Gyroflow Sync & Readout:** Rekam klip `CLIP_0001.mov` dengan `EIS = Off` dan `GCSV = Auto` (lakukan gerakan *pan* cepat bolak-balik di awal), buka di Gyroflow, lalu cek apakah *rolling shutter readout time* (`10.5 ms`) dan *readout direction* (`2` atau `3`) sudah meluruskan garis vertikal. Simpan angka hasil kalibrasi ke preset tiap lensa.

---

## 10. Prompt Siap-Tempel untuk Coding Agent

Simpan seluruh isi di atas sebagai **`SPEC.md`** di root repositori GitHub kamu, lalu kirim prompt ini:

```text
Baca SPEC.md di root repositori ini dengan teliti. Kamu bertugas membangun aplikasi iOS native "OpenGateCam" (Swift 5.9, SwiftUI, AVFoundation, Metal, CoreMotion, Accelerate/vDSP) khusus untuk iPhone 11 Pro (A13 Bionic, RAM 4GB, iOS 17+), di-build tanpa Mac melalui GitHub Actions (XcodeGen + unsigned .ipa).

Aturan teknis wajib:
1. Gunakan physical camera device terpisah (Ultra Wide 0.5x, Wide 1x, Telephoto 2x) dan API iOS 17 (`videoRotationAngle`, bukan `videoOrientation`).
2. Di format Open Gate 4:3 (4032x3024), selalu kunci native ISP stabilization ke `.off` dan gunakan Modul 2 Custom Gyro-EIS di shader Metal untuk preset 4K, 3K, dan 2K.
3. Implementasikan sidecar `GCSVLogger.swift` standar GYROFLOW IMU LOG v1.3 (mode Auto/Always/Off, 100 Hz, sinkron ke `firstFramePTS`, pre-roll & post-roll 200 ms, flush async di utility queue) yang tersimpan berdampingan di `Documents/Clips/`.
4. Set `captureSession.automaticallyConfiguresApplicationAudioSession = false` agar pilihan mic eksternal tidak ditimpa iOS; normalkan format PCM (Int16/Float32) sebelum dihitung dengan `vDSP`.
5. Jangan pernah menyimpan ring buffer frame 4K RGBA16F di RAM; gunakan `CVMetalTextureCache` zero-copy, `AVAssetWriterInputPixelBufferAdaptor` buffer pool, dan ScopesEngine downscaled 320x240.
6. Gunakan struct/JSON `LogProfileConstants` pluggable untuk slot Apple Log 2 Simulation (default Apple Log Gen 1 konstanta publik resmi). Jangan mengarang konstanta Apple Log 2 yang tidak resmi.

Kerjakan Fase 1 saja terlebih dahulu: buat struktur folder, `project.yml`, `.github/workflows/build.yml`, `Info.plist`, `OpenGateCamApp.swift`, `AppState.swift`, `CameraEngine.swift`, `FormatCatalog.swift`, `MetalPreviewView.swift`, `ClipStore.swift`, dan `VideoWriter.swift` dasar (Open Gate 4K/3K/2K). Pastikan tidak ada placeholder kosong atau private API. Setelah selesai, laporkan daftar file yang sudah dibuat beserta verifikasi build sebelum lanjut ke Fase 2.
```