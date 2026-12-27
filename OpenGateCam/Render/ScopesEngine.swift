import Foundation
import Metal

// MARK: - Scope Type & Output Snapshots

enum ScopeType: String, CaseIterable, Identifiable, Sendable {
    case histogram
    case waveform
    case rgbParade
    case off

    var id: String { rawValue }

    var label: String {
        switch self {
        case .histogram: return "Histogram"
        case .waveform: return "Waveform"
        case .rgbParade: return "RGB Parade"
        case .off: return "Off"
        }
    }

    var next: ScopeType {
        switch self {
        case .histogram: return .waveform
        case .waveform: return .rgbParade
        case .rgbParade: return .off
        case .off: return .histogram
        }
    }
}

struct ScopeFrameData: Sendable {
    let redBins: [Float]          // 64 bins [0..1]
    let greenBins: [Float]        // 64 bins [0..1]
    let blueBins: [Float]         // 64 bins [0..1]
    let lumaBins: [Float]         // 64 bins [0..1]
    let peakLumaPercent: Float    // 0..1 for Blackmagic vertical clip bar
    let waveformGrid: [Float]     // 64 cols x 32 rows (row 0 = bottom 0%, row 31 = top 100%)
    let paradeR: [Float]          // 32 cols x 32 rows
    let paradeG: [Float]          // 32 cols x 32 rows
    let paradeB: [Float]          // 32 cols x 32 rows

    static let empty = ScopeFrameData(
        redBins: Array(repeating: 0, count: 64),
        greenBins: Array(repeating: 0, count: 64),
        blueBins: Array(repeating: 0, count: 64),
        lumaBins: Array(repeating: 0, count: 64),
        peakLumaPercent: 0,
        waveformGrid: Array(repeating: 0, count: 64 * 32),
        paradeR: Array(repeating: 0, count: 32 * 32),
        paradeG: Array(repeating: 0, count: 32 * 32),
        paradeB: Array(repeating: 0, count: 32 * 32)
    )
}

// MARK: - ScopesEngine (Strict 320x240 Resolution Cap, ~15 Hz Utility Queue)

final class ScopesEngine {
    static let scopeWidth = 320
    static let scopeHeight = 240

    private let processingQueue = DispatchQueue(label: "com.opengatecam.scopes", qos: .utility)
    private let lock = NSLock()
    private var isBusy = false
    private var lastSubmitTime: TimeInterval = 0
    private var activeType: ScopeType = .histogram
    private var rawBytes = [UInt8](repeating: 0, count: scopeWidth * scopeHeight * 4)

    var onScopeUpdate: ((ScopeFrameData) -> Void)?

    func setScopeType(_ type: ScopeType) {
        lock.lock()
        activeType = type
        lock.unlock()
    }

    func shouldSampleNow(currentTime: TimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard activeType != .off, !isBusy else { return false }
        // ~15 Hz cap (66 ms interval) for low CPU/GPU overhead on A13
        guard currentTime - lastSubmitTime >= 0.066 else { return false }
        lastSubmitTime = currentTime
        isBusy = true
        return true
    }

    /// Reads the already-downscaled 320x240 BGRA8 GPU texture on a background utility queue.
    func processDownscaledTexture(_ texture: MTLTexture) {
        let width = min(texture.width, Self.scopeWidth)
        let height = min(texture.height, Self.scopeHeight)
        guard width > 0, height > 0 else {
            markIdle()
            return
        }

        lock.lock()
        let mode = activeType
        lock.unlock()

        guard mode != .off else {
            markIdle()
            return
        }

        processingQueue.async { [weak self] in
            guard let self else { return }
            defer { self.markIdle() }

            let bytesPerRow = width * 4
            let totalBytes = bytesPerRow * height
            if self.rawBytes.count < totalBytes {
                self.rawBytes = [UInt8](repeating: 0, count: totalBytes)
            }

            self.rawBytes.withUnsafeMutableBytes { ptr in
                guard let base = ptr.baseAddress else { return }
                texture.getBytes(
                    base,
                    bytesPerRow: bytesPerRow,
                    from: MTLRegionMake2D(0, 0, width, height),
                    mipmapLevel: 0
                )
            }

            let scope = Self.computeScopes(
                bgra: self.rawBytes,
                width: width,
                height: height,
                mode: mode
            )

            DispatchQueue.main.async { [weak self] in
                self?.onScopeUpdate?(scope)
            }
        }
    }

    private func markIdle() {
        lock.lock()
        isBusy = false
        lock.unlock()
    }

    private static func computeScopes(
        bgra: [UInt8],
        width: Int,
        height: Int,
        mode: ScopeType
    ) -> ScopeFrameData {
        let binCount = 64
        var rHist = [Int](repeating: 0, count: binCount)
        var gHist = [Int](repeating: 0, count: binCount)
        var bHist = [Int](repeating: 0, count: binCount)
        var yHist = [Int](repeating: 0, count: binCount)

        let wfCols = 64
        let wfRows = 32
        var wf = [Int](repeating: 0, count: wfCols * wfRows)

        let pCols = 32
        let pRows = 32
        var pR = [Int](repeating: 0, count: pCols * pRows)
        var pG = [Int](repeating: 0, count: pCols * pRows)
        var pB = [Int](repeating: 0, count: pCols * pRows)

        var peakY: Int = 0

        // Sample every 2nd pixel vertically & horizontally (160x120 = 19,200 samples -> <0.4ms on A13)
        let step = 2
        for y in stride(from: 0, to: height, by: step) {
            let rowOffset = y * width * 4
            for x in stride(from: 0, to: width, by: step) {
                let idx = rowOffset + x * 4
                let b = Int(bgra[idx])
                let g = Int(bgra[idx + 1])
                let r = Int(bgra[idx + 2])
                let luma = (54 * r + 183 * g + 19 * b) >> 8

                if luma > peakY { peakY = luma }

                rHist[r >> 2] += 1
                gHist[g >> 2] += 1
                bHist[b >> 2] += 1
                yHist[luma >> 2] += 1

                if mode == .waveform {
                    let col = (x * wfCols) / width
                    let row = min(wfRows - 1, luma >> 3)
                    wf[row * wfCols + col] += 1
                } else if mode == .rgbParade {
                    let col = (x * pCols) / width
                    let rowR = min(pRows - 1, r >> 3)
                    let rowG = min(pRows - 1, g >> 3)
                    let rowB = min(pRows - 1, b >> 3)
                    pR[rowR * pCols + col] += 1
                    pG[rowG * pCols + col] += 1
                    pB[rowB * pCols + col] += 1
                }
            }
        }

        let maxHist = Float(max(1, max(rHist.max() ?? 1, max(gHist.max() ?? 1, bHist.max() ?? 1))))
        let maxYHist = Float(max(1, yHist.max() ?? 1))

        let normR = rHist.map { min(1.0, Float($0) / maxHist) }
        let normG = gHist.map { min(1.0, Float($0) / maxHist) }
        let normB = bHist.map { min(1.0, Float($0) / maxHist) }
        let normY = yHist.map { min(1.0, Float($0) / maxYHist) }

        let wfScale: Float = 1.0 / Float(max(1, (height / step) / 8))
        let normWF = wf.map { min(1.0, Float($0) * wfScale) }

        let pScale: Float = 1.0 / Float(max(1, (height / step) / 6))
        let normPR = pR.map { min(1.0, Float($0) * pScale) }
        let normPG = pG.map { min(1.0, Float($0) * pScale) }
        let normPB = pB.map { min(1.0, Float($0) * pScale) }

        return ScopeFrameData(
            redBins: normR,
            greenBins: normG,
            blueBins: normB,
            lumaBins: normY,
            peakLumaPercent: Float(peakY) / 255.0,
            waveformGrid: normWF,
            paradeR: normPR,
            paradeG: normPG,
            paradeB: normPB
        )
    }
}
