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
}
