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
        case .appleLogGen1: return "Apple Log (Rec.2020)"
        case .appleLog2Slot: return "Apple Log 2 (Apple Wide Gamut)"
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
        case .ituR2020: return "ITU-R BT.2020 (Apple Log / Log 2)"
        }
    }
}

// MARK: - Pluggable OETF Log Constants (Official Apple Log / Log 2 Curve)

struct LogProfileConstants: Codable, Equatable, Sendable {
    var name: String
    var R0: Float
    var Rt: Float
    var c: Float
    var beta: Float
    var gamma: Float
    var delta: Float

    /// Official Apple Log / Apple Log 2 OETF constants (identical transfer curve; gamut differs).
    static let appleLogGen1 = LogProfileConstants(
        name: "Apple Log (Official)",
        R0: -0.05641088,
        Rt: 0.01,
        c: 47.28711236,
        beta: 0.00964052,
        gamma: 0.08550479,
        delta: 0.69336945
    )

    static let appleLog2BuiltIn = LogProfileConstants(
        name: "Apple Log 2 (Apple Wide Gamut)",
        R0: -0.05641088,
        Rt: 0.01,
        c: 47.28711236,
        beta: 0.00964052,
        gamma: 0.08550479,
        delta: 0.69336945
    )
}

// MARK: - LogProfiles Store & CIE 1931 Gamut Matrix Solver

enum LogProfiles {
    private static let appleLog2SlotKey = "opengatecam.color.appleLog2Slot"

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
            return loadAppleLog2Slot() ?? .appleLog2BuiltIn
        }
    }

    static func gamutMatrix(for profile: ColorProfileOption) -> simd_float3x3 {
        switch profile {
        case .rec709:
            return matrix_identity_float3x3
        case .appleLogGen1:
            return displayP3ToRec2020Matrix
        case .appleLog2Slot:
            return displayP3ToAppleWideGamutMatrix
        }
    }

    // MARK: - CIE 1931 D65 Chromaticity Primaries

    struct ChromaticityPrimaries {
        let r: SIMD2<Double>
        let g: SIMD2<Double>
        let b: SIMD2<Double>
        let white: SIMD2<Double>

        static let displayP3D65 = ChromaticityPrimaries(
            r: SIMD2<Double>(0.6800, 0.3200),
            g: SIMD2<Double>(0.2650, 0.6900),
            b: SIMD2<Double>(0.1500, 0.0600),
            white: SIMD2<Double>(0.3127, 0.3290)
        )

        static let rec2020D65 = ChromaticityPrimaries(
            r: SIMD2<Double>(0.7080, 0.2920),
            g: SIMD2<Double>(0.1700, 0.7970),
            b: SIMD2<Double>(0.1310, 0.0460),
            white: SIMD2<Double>(0.3127, 0.3290)
        )

        /// Official Apple Wide Gamut D65 primaries (OpenColorIO / Apple Log 2 spec).
        static let appleWideGamutD65 = ChromaticityPrimaries(
            r: SIMD2<Double>(0.7250, 0.3010),
            g: SIMD2<Double>(0.2210, 0.8140),
            b: SIMD2<Double>(0.0680, -0.0760),
            white: SIMD2<Double>(0.3127, 0.3290)
        )
    }

    /// Linear 3x3 matrix: Display P3 D65 -> Rec.2020 D65 (Apple Log Gen 1).
    static let displayP3ToRec2020Matrix: simd_float3x3 = {
        convertMatrix(from: .displayP3D65, to: .rec2020D65)
    }()

    /// Linear 3x3 matrix: Display P3 D65 -> Apple Wide Gamut D65 (Apple Log 2).
    static let displayP3ToAppleWideGamutMatrix: simd_float3x3 = {
        convertMatrix(from: .displayP3D65, to: .appleWideGamutD65)
    }()

    private static func convertMatrix(
        from src: ChromaticityPrimaries,
        to dst: ChromaticityPrimaries
    ) -> simd_float3x3 {
        let srcToXYZ = rgbToXYZMatrix(primaries: src)
        let dstToXYZ = rgbToXYZMatrix(primaries: dst)
        let m64 = simd_inverse(dstToXYZ) * srcToXYZ
        return simd_float3x3(columns: (
            SIMD3<Float>(Float(m64.columns.0.x), Float(m64.columns.0.y), Float(m64.columns.0.z)),
            SIMD3<Float>(Float(m64.columns.1.x), Float(m64.columns.1.y), Float(m64.columns.1.z)),
            SIMD3<Float>(Float(m64.columns.2.x), Float(m64.columns.2.y), Float(m64.columns.2.z))
        ))
    }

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
