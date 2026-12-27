import Foundation
import simd

// MARK: - Color Profile & Metadata Options

enum ColorProfileOption: String, CaseIterable, Identifiable, Sendable {
    case rec709
    case appleLogGen1
    case appleLog2Slot

    var id: String { rawValue }

    var label: String {
        switch self {
        case .rec709: return "Rec.709 / P3"
        case .appleLogGen1: return "Apple Log (Gen 1)"
        case .appleLog2Slot: return "Apple Log 2 (JSON Slot)"
        }
    }

    var shortLabel: String {
        switch self {
        case .rec709: return "Rec.709"
        case .appleLogGen1: return "Apple Log"
        case .appleLog2Slot: return "Apple Log 2"
        }
    }

    var usesSoftwareLog: Bool {
        self != .rec709
    }
}

enum ColorMetadataTag: String, CaseIterable, Identifiable, Sendable {
    case rec709Neutral
    case displayP3
    case ituR2020

    var id: String { rawValue }

    var label: String {
        switch self {
        case .rec709Neutral: return "Rec.709 (Neutral / Manual CST)"
        case .displayP3: return "Display P3 D65"
        case .ituR2020: return "ITU-R BT.2020 (Apple Log Gamut)"
        }
    }
}

// MARK: - Pluggable OETF Log Constants (Matched to Shaders.metal)

struct LogProfileConstants: Codable, Equatable, Sendable {
    var name: String
    var R0: Float
    var Rt: Float
    var c: Float
    var beta: Float
    var gamma: Float
    var delta: Float

    /// Official public Apple Log Gen 1 OETF constants (SPEC 6.2).
    static let appleLogGen1 = LogProfileConstants(
        name: "Apple Log Gen 1",
        R0: -0.05641088,
        Rt: 0.01,
        c: 47.28711236,
        beta: 0.00964052,
        gamma: 0.08550479,
        delta: 0.69336945
    )

    static let sampleTemplateJSON: String = """
    {
      "name": "Apple Log 2 Custom",
      "R0": -0.05641088,
      "Rt": 0.01,
      "c": 47.28711236,
      "beta": 0.00964052,
      "gamma": 0.08550479,
      "delta": 0.69336945
    }
    """
}

// MARK: - LogProfiles Store & CIE 1931 Gamut Matrix Math

enum LogProfiles {
    private static let appleLog2SlotKey = "opengatecam.color.appleLog2Slot"

    /// Returns persisted custom Apple Log 2 constants if user imported official JSON; nil if unconfigured.
    static func loadAppleLog2Slot() -> LogProfileConstants? {
        guard let data = UserDefaults.standard.data(forKey: appleLog2SlotKey),
              let decoded = try? JSONDecoder().decode(LogProfileConstants.self, from: data) else {
            return nil
        }
        return decoded
    }

    static func saveAppleLog2Slot(_ constants: LogProfileConstants) {
        if let data = try? JSONEncoder().encode(constants) {
            UserDefaults.standard.set(data, forKey: appleLog2SlotKey)
        }
    }

    static func clearAppleLog2Slot() {
        UserDefaults.standard.removeObject(forKey: appleLog2SlotKey)
    }

    static func importConstants(from url: URL) throws -> LogProfileConstants {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }
        let data = try Data(contentsOf: url)
        let decoded = try JSONDecoder().decode(LogProfileConstants.self, from: data)
        saveAppleLog2Slot(decoded)
        return decoded
    }

    static func activeConstants(for profile: ColorProfileOption) -> LogProfileConstants {
        switch profile {
        case .rec709, .appleLogGen1:
            return .appleLogGen1
        case .appleLog2Slot:
            // Never fabricate unofficial Apple Log 2 constants; fall back to official Gen 1 until JSON imported.
            return loadAppleLog2Slot() ?? .appleLogGen1
        }
    }

    // MARK: - CIE 1931 D65 Chromaticity -> RGB-to-XYZ & Display P3 -> Rec.2020 Matrix

    struct ChromaticityPrimaries {
        let r: SIMD2<Double>
        let g: SIMD2<Double>
        let b: SIMD2<Double>
        let white: SIMD2<Double>

        static let displayP3D65 = ChromaticityPrimaries(
            r: SIMD2<Double>(0.680, 0.320),
            g: SIMD2<Double>(0.265, 0.690),
            b: SIMD2<Double>(0.150, 0.060),
            white: SIMD2<Double>(0.3127, 0.3290)
        )

        static let rec2020D65 = ChromaticityPrimaries(
            r: SIMD2<Double>(0.708, 0.292),
            g: SIMD2<Double>(0.170, 0.797),
            b: SIMD2<Double>(0.131, 0.046),
            white: SIMD2<Double>(0.3127, 0.3290)
        )
    }

    /// Computes exact linear 3x3 matrix mapping Display P3 D65 RGB -> Rec.2020 D65 RGB.
    static let displayP3ToRec2020Matrix: simd_float3x3 = {
        let p3ToXYZ = rgbToXYZMatrix(primaries: .displayP3D65)
        let rec2020ToXYZ = rgbToXYZMatrix(primaries: .rec2020D65)
        let m64 = simd_inverse(rec2020ToXYZ) * p3ToXYZ
        return simd_float3x3(columns: (
            SIMD3<Float>(Float(m64.columns.0.x), Float(m64.columns.0.y), Float(m64.columns.0.z)),
            SIMD3<Float>(Float(m64.columns.1.x), Float(m64.columns.1.y), Float(m64.columns.1.z)),
            SIMD3<Float>(Float(m64.columns.2.x), Float(m64.columns.2.y), Float(m64.columns.2.z))
        ))
    }()

    private static func rgbToXYZMatrix(primaries: ChromaticityPrimaries) -> simd_double3x3 {
        func xyToXYZ(_ xy: SIMD2<Double>) -> SIMD3<Double> {
            SIMD3<Double>(xy.x / xy.y, 1.0, (1.0 - xy.x - xy.y) / xy.y)
        }

        let rXYZ = xyToXYZ(primaries.r)
        let gXYZ = xyToXYZ(primaries.g)
        let bXYZ = xyToXYZ(primaries.b)
        let wXYZ = xyToXYZ(primaries.white)

        let m = simd_double3x3(columns: (rXYZ, gXYZ, bXYZ))
        let s = simd_inverse(m) * wXYZ
        return simd_double3x3(columns: (
            rXYZ * s.x,
            gXYZ * s.y,
            bXYZ * s.z
        ))
    }
}
