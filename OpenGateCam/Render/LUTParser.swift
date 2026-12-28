import Foundation
import Metal
import simd

// MARK: - LUT Application Mode

enum LUTApplicationMode: String, CaseIterable, Identifiable, Sendable {
    case off
    case previewOnly
    case burnIn

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: return "Off"
        case .previewOnly: return "Preview Only (Clean Log File)"
        case .burnIn: return "Burn-In (Bake into Video)"
        }
    }

    var shortLabel: String {
        switch self {
        case .off: return "OFF"
        case .previewOnly: return "PREVIEW"
        case .burnIn: return "BURN-IN"
        }
    }
}

// MARK: - Loaded 3D LUT Descriptor

struct LoadedLUT: Identifiable, Equatable {
    let id: String
    let title: String
    let fileURL: URL
    let size: Int
    let domainMin: SIMD3<Float>
    let domainMax: SIMD3<Float>
    let texture: MTLTexture

    static func == (lhs: LoadedLUT, rhs: LoadedLUT) -> Bool {
        lhs.id == rhs.id && lhs.size == rhs.size
    }
}

// MARK: - LUTParser Errors

enum LUTParserError: LocalizedError {
    case unreadableFile
    case unsupportedSize(Int)
    case missingSizeHeader
    case incompleteData(expected: Int, actual: Int)
    case textureCreationFailed

    var errorDescription: String? {
        switch self {
        case .unreadableFile:
            return "File .cube tidak bisa dibaca."
        case .unsupportedSize(let size):
            return "Ukuran LUT_3D_SIZE \(size) tidak didukung (hanya 17, 33, atau 65)."
        case .missingSizeHeader:
            return "Header LUT_3D_SIZE tidak ditemukan di file .cube."
        case .incompleteData(let expected, let actual):
            return "Jumlah baris data .cube tidak cocok (diharapkan \(expected), terbaca \(actual))."
        case .textureCreationFailed:
            return "Gagal membuat MTLTexture 3D (.rgba16Float) di GPU."
        }
    }
}

// MARK: - .cube 3D LUT Parser & Persistent Library (Documents/LUTs/)

enum LUTParser {
    static let supportedSizes: Set<Int> = [17, 33, 65]

    static var lutsDirectoryURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("LUTs", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    static func listSavedLUTURLs() -> [URL] {
        let dir = lutsDirectoryURL
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
        return urls
            .filter { $0.pathExtension.lowercased() == "cube" }
            .sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// Copies a user-selected `.cube` file into `Documents/LUTs/` and parses it into a 3D `MTLTexture`.
    static func importAndLoadCube(from sourceURL: URL, device: MTLDevice) throws -> LoadedLUT {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessed { sourceURL.stopAccessingSecurityScopedResource() }
        }

        let destURL = lutsDirectoryURL.appendingPathComponent(sourceURL.lastPathComponent)
        if FileManager.default.fileExists(atPath: destURL.path) {
            try? FileManager.default.removeItem(at: destURL)
        }
        try FileManager.default.copyItem(at: sourceURL, to: destURL)
        return try loadCube(from: destURL, device: device)
    }

    static func deleteSavedLUT(at url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    /// Parses an Adobe/Resolve `.cube` file (R fastest, G middle, B slowest) into `.type3D` `.rgba16Float`.
    static func loadCube(from url: URL, device: MTLDevice) throws -> LoadedLUT {
        guard let content = try? String(contentsOf: url, encoding: .utf8) ?? String(contentsOf: url, encoding: .ascii) else {
            throw LUTParserError.unreadableFile
        }

        var title = url.deletingPathExtension().lastPathComponent
        var lutSize: Int?
        var domainMin = SIMD3<Float>(0, 0, 0)
        var domainMax = SIMD3<Float>(1, 1, 1)
        var entries: [Float16] = []

        let lines = content.components(separatedBy: .newlines)
        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }

            let upper = trimmed.uppercased()
            if upper.hasPrefix("TITLE") {
                let rawTitle = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                if !rawTitle.isEmpty { title = rawTitle }
                continue
            }
            if upper.hasPrefix("LUT_3D_SIZE") {
                let parts = trimmed.split(whereSeparator: \.isWhitespace)
                if parts.count >= 2, let parsed = Int(parts[1]) {
                    guard supportedSizes.contains(parsed) else {
                        throw LUTParserError.unsupportedSize(parsed)
                    }
                    lutSize = parsed
                    entries.reserveCapacity(parsed * parsed * parsed * 4)
                }
                continue
            }
            if upper.hasPrefix("DOMAIN_MIN") {
                let parts = trimmed.split(whereSeparator: \.isWhitespace)
                if parts.count >= 4,
                   let x = Float(parts[1]), let y = Float(parts[2]), let z = Float(parts[3]) {
                    domainMin = SIMD3<Float>(x, y, z)
                }
                continue
            }
            if upper.hasPrefix("DOMAIN_MAX") {
                let parts = trimmed.split(whereSeparator: \.isWhitespace)
                if parts.count >= 4,
                   let x = Float(parts[1]), let y = Float(parts[2]), let z = Float(parts[3]) {
                    domainMax = SIMD3<Float>(x, y, z)
                }
                continue
            }
            if upper.hasPrefix("LUT_1D_SIZE") || upper.hasPrefix("LUT_3D_INPUT_RANGE") {
                continue
            }

            let parts = trimmed.split(whereSeparator: \.isWhitespace)
            if parts.count >= 3,
               let r = Float(parts[0]),
               let g = Float(parts[1]),
               let b = Float(parts[2]) {
                entries.append(Float16(r))
                entries.append(Float16(g))
                entries.append(Float16(b))
                entries.append(Float16(1.0))
            }
        }

        guard let size = lutSize else {
            throw LUTParserError.missingSizeHeader
        }
        let expectedCount = size * size * size
        let actualCount = entries.count / 4
        guard actualCount == expectedCount else {
            throw LUTParserError.incompleteData(expected: expectedCount, actual: actualCount)
        }

        let descriptor = MTLTextureDescriptor()
        descriptor.textureType = .type3D
        descriptor.pixelFormat = .rgba16Float
        descriptor.width = size
        descriptor.height = size
        descriptor.depth = size
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared

        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw LUTParserError.textureCreationFailed
        }

        let bytesPerRow = size * 4 * MemoryLayout<Float16>.stride
        let bytesPerImage = bytesPerRow * size
        let region = MTLRegion(
            origin: MTLOrigin(x: 0, y: 0, z: 0),
            size: MTLSize(width: size, height: size, depth: size)
        )

        entries.withUnsafeBytes { rawBuffer in
            if let baseAddr = rawBuffer.baseAddress {
                texture.replace(
                    region: region,
                    mipmapLevel: 0,
                    slice: 0,
                    withBytes: baseAddr,
                    bytesPerRow: bytesPerRow,
                    bytesPerImage: bytesPerImage
                )
            }
        }

        return LoadedLUT(
            id: url.lastPathComponent,
            title: title,
            fileURL: url,
            size: size,
            domainMin: domainMin,
            domainMax: domainMax,
            texture: texture
        )
    }

    // MARK: - Core Image RGBA Float32 Parser, 33^3 Resampler & Zlib Helpers (Embed LUT / Media Preview)

    /// Parses `.cube` text into RGBA Float32 cube data suitable for `CIColorCubeWithColorSpace`.
    static func parseCubeTextToRGBAFloat32(_ content: String) -> (dimension: Int, data: Data)? {
        var lutSize: Int?
        var floats: [Float] = []

        for rawLine in content.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }

            let upper = trimmed.uppercased()
            if upper.hasPrefix("TITLE") || upper.hasPrefix("DOMAIN_MIN") ||
                upper.hasPrefix("DOMAIN_MAX") || upper.hasPrefix("LUT_1D_SIZE") ||
                upper.hasPrefix("LUT_3D_INPUT_RANGE") {
                continue
            }
            if upper.hasPrefix("LUT_3D_SIZE") {
                let parts = trimmed.split(whereSeparator: \.isWhitespace)
                if parts.count >= 2, let parsed = Int(parts[1]), parsed >= 2, parsed <= 65 {
                    lutSize = parsed
                    floats.reserveCapacity(parsed * parsed * parsed * 4)
                }
                continue
            }

            let parts = trimmed.split(whereSeparator: \.isWhitespace)
            if parts.count >= 3,
               let r = Float(parts[0]),
               let g = Float(parts[1]),
               let b = Float(parts[2]) {
                floats.append(min(max(r, 0.0), 1.0))
                floats.append(min(max(g, 0.0), 1.0))
                floats.append(min(max(b, 0.0), 1.0))
                floats.append(1.0)
            }
        }

        guard let dim = lutSize, floats.count == dim * dim * dim * 4 else { return nil }
        let data = floats.withUnsafeBufferPointer { Data(buffer: $0) }
        return (dim, data)
    }

    static func parseCubeURLToRGBAFloat32(_ url: URL) -> (dimension: Int, data: Data)? {
        guard let content = try? String(contentsOf: url, encoding: .utf8) ?? String(contentsOf: url, encoding: .ascii) else {
            return nil
        }
        return parseCubeTextToRGBAFloat32(content)
    }

    /// Resamples any 17/33/65-point `.cube` text into a clean 33x33x33 `.cube` text (trilinear interpolation).
    static func normalizeCubeFileTo33Text(url: URL, title: String) -> String? {
        guard let content = try? String(contentsOf: url, encoding: .utf8) ?? String(contentsOf: url, encoding: .ascii),
              let (srcDim, data) = parseCubeTextToRGBAFloat32(content) else {
            return nil
        }
        if srcDim == 33 {
            return content
        }

        let srcFloats: [Float] = data.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Float.self))
        }

        func sample(r: Int, g: Int, b: Int) -> SIMD3<Float> {
            let rr = min(max(r, 0), srcDim - 1)
            let gg = min(max(g, 0), srcDim - 1)
            let bb = min(max(b, 0), srcDim - 1)
            let idx = ((bb * srcDim + gg) * srcDim + rr) * 4
            return SIMD3<Float>(srcFloats[idx], srcFloats[idx + 1], srcFloats[idx + 2])
        }

        func trilinear(_ uvw: SIMD3<Float>) -> SIMD3<Float> {
            let scaled = uvw * Float(srcDim - 1)
            let r0 = Int(floor(scaled.x)), g0 = Int(floor(scaled.y)), b0 = Int(floor(scaled.z))
            let fr = scaled.x - Float(r0), fg = scaled.y - Float(g0), fb = scaled.z - Float(b0)

            let c000 = sample(r: r0, g: g0, b: b0)
            let c100 = sample(r: r0 + 1, g: g0, b: b0)
            let c010 = sample(r: r0, g: g0 + 1, b: b0)
            let c110 = sample(r: r0 + 1, g: g0 + 1, b: b0)
            let c001 = sample(r: r0, g: g0, b: b0 + 1)
            let c101 = sample(r: r0 + 1, g: g0, b: b0 + 1)
            let c011 = sample(r: r0, g: g0 + 1, b: b0 + 1)
            let c111 = sample(r: r0 + 1, g: g0 + 1, b: b0 + 1)

            let c00 = c000 + (c100 - c000) * fr
            let c10 = c010 + (c110 - c010) * fr
            let c01 = c001 + (c101 - c001) * fr
            let c11 = c011 + (c111 - c011) * fr

            let c0 = c00 + (c10 - c00) * fg
            let c1 = c01 + (c11 - c01) * fg
            return c0 + (c1 - c0) * fb
        }

        let dstDim = 33
        let denom = Float(dstDim - 1)
        var lines: [String] = []
        lines.reserveCapacity(dstDim * dstDim * dstDim + 8)
        lines.append("# Resampled 33x33x33 Display LUT by OpenGateCam")
        lines.append("TITLE \"\(title)\"")
        lines.append("LUT_3D_SIZE \(dstDim)")
        lines.append("DOMAIN_MIN 0.0 0.0 0.0")
        lines.append("DOMAIN_MAX 1.0 1.0 1.0")

        for bIdx in 0..<dstDim {
            let b = Float(bIdx) / denom
            for gIdx in 0..<dstDim {
                let g = Float(gIdx) / denom
                for rIdx in 0..<dstDim {
                    let r = Float(rIdx) / denom
                    let out = trilinear(SIMD3<Float>(r, g, b))
                    lines.append(String(format: "%.6f %.6f %.6f", out.x, out.y, out.z))
                }
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func compressUTF8(_ text: String) -> Data? {
        guard let raw = text.data(using: .utf8) else { return nil }
        return try? (raw as NSData).compressed(using: .zlib) as Data
    }

    static func decompressUTF8(_ data: Data) -> String? {
        guard let raw = try? (data as NSData).decompressed(using: .zlib) as Data else { return nil }
        return String(data: raw, encoding: .utf8)
    }
}
