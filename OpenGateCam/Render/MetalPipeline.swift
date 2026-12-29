import CoreVideo
import Foundation
import Metal
import MetalKit
import QuartzCore
import simd

// MARK: - Viewfinder Preview Resolution (360p / 720p / 1080p / Max)

enum ViewfinderResolutionOption: String, CaseIterable, Identifiable, Sendable {
    case p360
    case p720
    case p1080
    case maxOutput

    var id: String { rawValue }

    var label: String {
        switch self {
        case .p360: return "360p (Coolest)"
        case .p720: return "720p (Smooth Default)"
        case .p1080: return "1080p (Sharp)"
        case .maxOutput: return "Max (Native Retina)"
        }
    }

    var shortLabel: String {
        switch self {
        case .p360: return "360p"
        case .p720: return "720p"
        case .p1080: return "1080p"
        case .maxOutput: return "MAX"
        }
    }

    /// Maximum short-edge height in pixels for the preview `MTKView` drawable (nil = native Retina scale).
    var maxShortEdgePixels: CGFloat? {
        switch self {
        case .p360: return 360
        case .p720: return 720
        case .p1080: return 1080
        case .maxOutput: return nil
        }
    }
}

// MARK: - Digital Black Pro-Mist Highlight Bloom Option

enum BlackProMistLevel: String, CaseIterable, Identifiable, Codable, Sendable {
    case off
    case subtle
    case medium
    case strong

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: return "Off"
        case .subtle: return "1/8 (Subtle)"
        case .medium: return "1/4 (Medium)"
        case .strong: return "1/2 (Strong Dreamy)"
        }
    }

    var shortLabel: String {
        switch self {
        case .off: return "OFF"
        case .subtle: return "1/8"
        case .medium: return "1/4"
        case .strong: return "1/2"
        }
    }

    var shaderStrength: Float {
        switch self {
        case .off: return 0.0
        case .subtle: return 0.42
        case .medium: return 0.78
        case .strong: return 1.25
        }
    }
}

// MARK: - Peaking Color Option

enum FocusPeakingColor: String, CaseIterable, Identifiable, Sendable {
    case green
    case red
    case yellow
    case cyan

    var id: String { rawValue }
    var label: String { rawValue.capitalized }

    var rgb: SIMD3<Float> {
        switch self {
        case .green: return SIMD3<Float>(0.10, 0.98, 0.25)
        case .red: return SIMD3<Float>(1.00, 0.15, 0.15)
        case .yellow: return SIMD3<Float>(1.00, 0.90, 0.10)
        case .cyan: return SIMD3<Float>(0.10, 0.90, 1.00)
        }
    }
}

// MARK: - Shared Shader Uniforms (Must match Shaders.metal byte-for-byte: 272 bytes)

struct LogShaderParams {
    var R0: Float
    var Rt: Float
    var c: Float
    var beta: Float
    var gamma: Float
    var delta: Float
    var enableGammaAssist: UInt32
    var mirrorPreviewX: UInt32

    init(from constants: LogProfileConstants, enableGammaAssist: Bool, mirrorPreviewX: Bool) {
        self.R0 = constants.R0
        self.Rt = constants.Rt
        self.c = constants.c
        self.beta = constants.beta
        self.gamma = constants.gamma
        self.delta = constants.delta
        self.enableGammaAssist = enableGammaAssist ? 1 : 0
        self.mirrorPreviewX = mirrorPreviewX ? 1 : 0
    }
}

struct PipelineUniforms {
    var homography: simd_float3x3
    var gamutMatrix: simd_float3x3
    var logParams: LogShaderParams
    var lutDomainMin: SIMD3<Float>
    var lutDomainMax: SIMD3<Float>
    var peakingColor: SIMD3<Float>
    var uvScale: SIMD2<Float>
    var eisScale: SIMD2<Float>
    var sourceSize: SIMD2<Float>
    var temporalWeight: Float
    var zebraThreshold: Float
    var peakingThreshold: Float
    var timeSeconds: Float
    var isFullRange: UInt32
    var useBicubic: UInt32
    var enableLog: UInt32
    var enableLUT: UInt32
    var lutSize: UInt32
    var enableZebra: UInt32
    var enablePeaking: UInt32
    var enableFalseColor: UInt32
    var isRecordPass: UInt32
    var useBT2020YCbCr: UInt32
    var isoDigitalGain: Float
    var proMistStrength: Float
    var _pad1: UInt32
    var _pad2: UInt32
}

// MARK: - Pipeline Configuration Snapshot

struct PipelineRenderConfig {
    var colorProfile: ColorProfileOption = .rec709
    var logConstants: LogProfileConstants = .appleLogGen1
    var colorMetadata: ColorMetadataTag = .displayP3
    var enableGammaAssist: Bool = true
    var isoDigitalGain: Float = 1.0
    var proMistLevel: BlackProMistLevel = .off
    var proMistBakeToRecord: Bool = false
    var mirrorFrontPreview: Bool = true
    var isFrontCamera: Bool = false
    var lutMode: LUTApplicationMode = .off
    var activeLUT: LoadedLUT?
    var temporalBlendFrames: Int = 1
    var enableZebra: Bool = false
    var zebraThreshold: Float = 0.90
    var enablePeaking: Bool = false
    var peakingColor: FocusPeakingColor = .green
    var enableFalseColor: Bool = false
}

// MARK: - MetalPipeline (Event-Driven Smooth Preview + Zero-Copy 8/10-bit Record + Scopes)

final class MetalPipeline: NSObject {
    let device: MTLDevice
    let scopesEngine = ScopesEngine()

    private let commandQueue: MTLCommandQueue
    private let bgraPipelineState: MTLRenderPipelineState
    private let ycbcr10BitComputeState: MTLComputePipelineState

    private var previewTextureCache: CVMetalTextureCache?
    private var recordTextureCache: CVMetalTextureCache?

    private let dummyLUT3D: MTLTexture
    private let dummyPrev2D: MTLTexture
    private let scopeDownscaleTexture: MTLTexture

    private var temporalAccumA: MTLTexture?
    private var temporalAccumB: MTLTexture?
    private var temporalUseAAsPrev = true
    private var temporalHasSeed = false

    private let stateLock = NSLock()
    private var latestPreviewBuffer: CVPixelBuffer?
    private var latestPreviewHomography: simd_float3x3 = matrix_identity_float3x3
    private var latestPreviewCropScale: Float = 1.0
    private var renderConfig = PipelineRenderConfig()

    private weak var attachedPreviewView: MTKView?
    private weak var attachedExternalView: MTKView?
    private var pendingPreviewDraw = false

    private var recordFrameCounter: UInt64 = 0
    private var previewFrameCounter: UInt64 = 0
    private let startTime = CACurrentMediaTime()

    override init() {
        guard let metalDevice = MTLCreateSystemDefaultDevice() else {
            fatalError("OpenGateCam requires a Metal-capable iOS device.")
        }
        guard let queue = metalDevice.makeCommandQueue() else {
            fatalError("Failed to create Metal command queue.")
        }
        guard let library = metalDevice.makeDefaultLibrary(),
              let vertexFn = library.makeFunction(name: "fullscreenVertex"),
              let fragmentFn = library.makeFunction(name: "mainCameraFragment"),
              let kernel10BitFn = library.makeFunction(name: "renderToYCbCr10BitKernel") else {
            fatalError("Failed to load OpenGateCam Metal shaders.")
        }

        let renderDesc = MTLRenderPipelineDescriptor()
        renderDesc.label = "OpenGateCam Single-Pass BGRA Pipeline"
        renderDesc.vertexFunction = vertexFn
        renderDesc.fragmentFunction = fragmentFn
        renderDesc.colorAttachments[0].pixelFormat = .bgra8Unorm

        let bgraState: MTLRenderPipelineState
        let compute10State: MTLComputePipelineState
        do {
            bgraState = try metalDevice.makeRenderPipelineState(descriptor: renderDesc)
            compute10State = try metalDevice.makeComputePipelineState(function: kernel10BitFn)
        } catch {
            fatalError("Failed to compile Metal pipeline states: \(error)")
        }

        let lutDesc = MTLTextureDescriptor()
        lutDesc.textureType = .type3D
        lutDesc.pixelFormat = .rgba16Float
        lutDesc.width = 1
        lutDesc.height = 1
        lutDesc.depth = 1
        lutDesc.usage = [.shaderRead]
        lutDesc.storageMode = .shared
        guard let dummy3D = metalDevice.makeTexture(descriptor: lutDesc) else {
            fatalError("Failed to allocate dummy 3D texture.")
        }

        let prevDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false
        )
        prevDesc.usage = [.shaderRead]
        prevDesc.storageMode = .shared
        guard let dummy2D = metalDevice.makeTexture(descriptor: prevDesc) else {
            fatalError("Failed to allocate dummy 2D texture.")
        }

        let scopeDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: ScopesEngine.scopeWidth,
            height: ScopesEngine.scopeHeight,
            mipmapped: false
        )
        scopeDesc.usage = [.renderTarget, .shaderRead]
        scopeDesc.storageMode = .shared
        guard let scopeTex = metalDevice.makeTexture(descriptor: scopeDesc) else {
            fatalError("Failed to allocate 320x240 scope texture.")
        }

        self.device = metalDevice
        self.commandQueue = queue
        self.bgraPipelineState = bgraState
        self.ycbcr10BitComputeState = compute10State
        self.dummyLUT3D = dummy3D
        self.dummyPrev2D = dummy2D
        self.scopeDownscaleTexture = scopeTex

        super.init()

        var pCache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, metalDevice, nil, &pCache)
        self.previewTextureCache = pCache

        var rCache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, metalDevice, nil, &rCache)
        self.recordTextureCache = rCache
    }

    // MARK: - Preview View Attachment (Event-Driven Zero-Judder Redraw)

    func attachPreviewView(_ view: MTKView) {
        stateLock.lock()
        attachedPreviewView = view
        stateLock.unlock()
    }

    func attachExternalView(_ view: MTKView?) {
        stateLock.lock()
        attachedExternalView = view
        stateLock.unlock()
    }

    func requestPreviewRedraw() {
        stateLock.lock()
        let mainView = attachedPreviewView
        let extView = attachedExternalView
        guard !pendingPreviewDraw, (mainView != nil || extView != nil) else {
            stateLock.unlock()
            return
        }
        pendingPreviewDraw = true
        stateLock.unlock()

        DispatchQueue.main.async { [weak self, weak mainView, weak extView] in
            guard let self else { return }
            self.stateLock.lock()
            self.pendingPreviewDraw = false
            self.stateLock.unlock()
            mainView?.setNeedsDisplay()
            extView?.setNeedsDisplay()
        }
    }

    // MARK: - Config & Frame Ingestion

    func updateConfig(_ update: (inout PipelineRenderConfig) -> Void) {
        stateLock.lock()
        let prevBlend = renderConfig.temporalBlendFrames
        update(&renderConfig)
        if renderConfig.temporalBlendFrames != prevBlend {
            temporalHasSeed = false
        }
        stateLock.unlock()
        requestPreviewRedraw()
    }

    func resetTemporalHistory() {
        stateLock.lock()
        temporalHasSeed = false
        stateLock.unlock()
    }

    func updatePreviewFrame(
        pixelBuffer: CVPixelBuffer,
        homography: simd_float3x3,
        eisScale: Float,
        zoomScale: Float
    ) {
        let combinedScale = max(0.15, min(1.0, eisScale / max(1.0, zoomScale)))
        stateLock.lock()
        latestPreviewBuffer = pixelBuffer
        latestPreviewHomography = homography
        latestPreviewCropScale = combinedScale
        stateLock.unlock()
        requestPreviewRedraw()
    }

    // MARK: - Zero-Copy Record Pass (8-bit BGRA OR 10-bit x420)

    func renderForRecording(
        sourceBuffer: CVPixelBuffer,
        destinationBuffer: CVPixelBuffer,
        homography: simd_float3x3,
        eisScale: Float,
        zoomScale: Float,
        is10BitYCbCr: Bool
    ) -> Bool {
        guard let cache = recordTextureCache,
              CVPixelBufferIsPlanar(sourceBuffer),
              CVPixelBufferGetPlaneCount(sourceBuffer) >= 2 else {
            return false
        }

        let srcWidth = CVPixelBufferGetWidthOfPlane(sourceBuffer, 0)
        let srcHeight = CVPixelBufferGetHeightOfPlane(sourceBuffer, 0)
        let chromaWidth = CVPixelBufferGetWidthOfPlane(sourceBuffer, 1)
        let chromaHeight = CVPixelBufferGetHeightOfPlane(sourceBuffer, 1)
        guard srcWidth > 0, srcHeight > 0 else { return false }

        guard let lumaCVTex = makeTexture(
            cache: cache, pixelBuffer: sourceBuffer, pixelFormat: .r8Unorm,
            width: srcWidth, height: srcHeight, planeIndex: 0
        ),
        let chromaCVTex = makeTexture(
            cache: cache, pixelBuffer: sourceBuffer, pixelFormat: .rg8Unorm,
            width: chromaWidth, height: chromaHeight, planeIndex: 1
        ),
        let lumaTexture = CVMetalTextureGetTexture(lumaCVTex),
        let chromaTexture = CVMetalTextureGetTexture(chromaCVTex) else {
            return false
        }

        stateLock.lock()
        let cfg = renderConfig
        stateLock.unlock()

        let dstWidth = is10BitYCbCr
            ? CVPixelBufferGetWidthOfPlane(destinationBuffer, 0)
            : CVPixelBufferGetWidth(destinationBuffer)
        let dstHeight = is10BitYCbCr
            ? CVPixelBufferGetHeightOfPlane(destinationBuffer, 0)
            : CVPixelBufferGetHeight(destinationBuffer)
        guard dstWidth > 0, dstHeight > 0 else { return false }

        let isFullRange = CVPixelBufferGetPixelFormatType(sourceBuffer) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let combinedScale = max(0.15, min(1.0, eisScale / max(1.0, zoomScale)))
        let needsScale = (srcWidth != dstWidth) || (srcHeight != dstHeight) || (combinedScale < 0.999)

        var prevTexForPass: MTLTexture = dummyPrev2D
        var temporalWeight: Float = 0.0
        if cfg.temporalBlendFrames > 1 {
            ensureTemporalTextures(width: dstWidth, height: dstHeight)
            if temporalHasSeed, let prev = (temporalUseAAsPrev ? temporalAccumA : temporalAccumB) {
                prevTexForPass = prev
                temporalWeight = 1.0 / Float(cfg.temporalBlendFrames)
            }
        } else if temporalAccumA != nil {
            temporalAccumA = nil
            temporalAccumB = nil
            temporalHasSeed = false
        }

        let enableBurnInLUT = (cfg.lutMode == .burnIn) && (cfg.activeLUT != nil)
        let lutTexture = enableBurnInLUT ? (cfg.activeLUT?.texture ?? dummyLUT3D) : dummyLUT3D

        var uniforms = buildUniforms(
            cfg: cfg,
            homography: homography,
            uvScale: SIMD2<Float>(1.0, 1.0),
            cropScale: combinedScale,
            sourceWidth: srcWidth,
            sourceHeight: srcHeight,
            isFullRange: isFullRange,
            useBicubic: needsScale,
            enableLUT: enableBurnInLUT,
            temporalWeight: temporalWeight,
            isRecordPass: true
        )

        guard let commandBuffer = commandQueue.makeCommandBuffer() else { return false }
        commandBuffer.label = is10BitYCbCr ? "OpenGateCam 10-bit Record Pass" : "OpenGateCam 8-bit Record Pass"

        if cfg.temporalBlendFrames > 1,
           let nextAccum = (temporalUseAAsPrev ? temporalAccumB : temporalAccumA) {
            var accumUniforms = uniforms
            accumUniforms.enableLog = 0
            accumUniforms.enableLUT = 0
            let accumPass = MTLRenderPassDescriptor()
            accumPass.colorAttachments[0].texture = nextAccum
            accumPass.colorAttachments[0].loadAction = .dontCare
            accumPass.colorAttachments[0].storeAction = .store
            if let enc = commandBuffer.makeRenderCommandEncoder(descriptor: accumPass) {
                enc.setRenderPipelineState(bgraPipelineState)
                enc.setFragmentTexture(lumaTexture, index: 0)
                enc.setFragmentTexture(chromaTexture, index: 1)
                enc.setFragmentTexture(dummyLUT3D, index: 2)
                enc.setFragmentTexture(prevTexForPass, index: 3)
                enc.setFragmentBytes(&accumUniforms, length: MemoryLayout<PipelineUniforms>.stride, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                enc.endEncoding()
            }
        }

        if is10BitYCbCr {
            let dstChromaW = CVPixelBufferGetWidthOfPlane(destinationBuffer, 1)
            let dstChromaH = CVPixelBufferGetHeightOfPlane(destinationBuffer, 1)

            guard let outYCV = makeTexture(
                cache: cache, pixelBuffer: destinationBuffer, pixelFormat: .r16Unorm,
                width: dstWidth, height: dstHeight, planeIndex: 0, usage: .shaderWrite
            ),
            let outUVCV = makeTexture(
                cache: cache, pixelBuffer: destinationBuffer, pixelFormat: .rg16Unorm,
                width: dstChromaW, height: dstChromaH, planeIndex: 1, usage: .shaderWrite
            ),
            let outYTex = CVMetalTextureGetTexture(outYCV),
            let outUVTex = CVMetalTextureGetTexture(outUVCV),
            let computeEnc = commandBuffer.makeComputeCommandEncoder() else {
                return false
            }

            computeEnc.setComputePipelineState(ycbcr10BitComputeState)
            computeEnc.setTexture(lumaTexture, index: 0)
            computeEnc.setTexture(chromaTexture, index: 1)
            computeEnc.setTexture(lutTexture, index: 2)
            computeEnc.setTexture(prevTexForPass, index: 3)
            computeEnc.setTexture(outYTex, index: 4)
            computeEnc.setTexture(outUVTex, index: 5)
            computeEnc.setBytes(&uniforms, length: MemoryLayout<PipelineUniforms>.stride, index: 0)

            let tgSize = MTLSize(width: 16, height: 16, depth: 1)
            let gridSize = MTLSize(width: dstChromaW, height: dstChromaH, depth: 1)
            computeEnc.dispatchThreads(gridSize, threadsPerThreadgroup: tgSize)
            computeEnc.endEncoding()

            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            withExtendedLifetime((lumaCVTex, chromaCVTex, outYCV, outUVCV)) {}
        } else {
            guard let destCVTex = makeTexture(
                cache: cache, pixelBuffer: destinationBuffer, pixelFormat: .bgra8Unorm,
                width: dstWidth, height: dstHeight, planeIndex: 0, usage: .renderTarget
            ),
            let destTexture = CVMetalTextureGetTexture(destCVTex) else {
                return false
            }

            let renderPass = MTLRenderPassDescriptor()
            renderPass.colorAttachments[0].texture = destTexture
            renderPass.colorAttachments[0].loadAction = .dontCare
            renderPass.colorAttachments[0].storeAction = .store

            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPass) else {
                return false
            }
            encoder.setRenderPipelineState(bgraPipelineState)
            encoder.setFragmentTexture(lumaTexture, index: 0)
            encoder.setFragmentTexture(chromaTexture, index: 1)
            encoder.setFragmentTexture(lutTexture, index: 2)
            encoder.setFragmentTexture(prevTexForPass, index: 3)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<PipelineUniforms>.stride, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()

            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            withExtendedLifetime((lumaCVTex, chromaCVTex, destCVTex)) {}
        }

        if cfg.temporalBlendFrames > 1 {
            temporalUseAAsPrev.toggle()
            temporalHasSeed = true
        }

        recordFrameCounter &+= 1
        if recordFrameCounter % 8 == 0 {
            CVMetalTextureCacheFlush(cache, 0)
        }
        return commandBuffer.status == .completed
    }

    // MARK: - Helpers

    private func ensureTemporalTextures(width: Int, height: Int) {
        if let existing = temporalAccumA, existing.width == width, existing.height == height { return }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
        )
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .private
        temporalAccumA = device.makeTexture(descriptor: desc)
        temporalAccumB = device.makeTexture(descriptor: desc)
        temporalHasSeed = false
        temporalUseAAsPrev = true
    }

    private func buildUniforms(
        cfg: PipelineRenderConfig,
        homography: simd_float3x3,
        uvScale: SIMD2<Float>,
        cropScale: Float,
        sourceWidth: Int,
        sourceHeight: Int,
        isFullRange: Bool,
        useBicubic: Bool,
        enableLUT: Bool,
        temporalWeight: Float,
        isRecordPass: Bool
    ) -> PipelineUniforms {
        let useLog = cfg.colorProfile.usesSoftwareLog
        let gamutMat = LogProfiles.gamutMatrix(for: cfg.colorProfile)
        let lutMin = cfg.activeLUT?.domainMin ?? SIMD3<Float>(0, 0, 0)
        let lutMax = cfg.activeLUT?.domainMax ?? SIMD3<Float>(1, 1, 1)
        let lutSize = UInt32(cfg.activeLUT?.size ?? 0)
        let useBT2020 = cfg.colorMetadata.isBT2020Family || useLog
        let mirrorX = !isRecordPass && cfg.isFrontCamera && cfg.mirrorFrontPreview

        return PipelineUniforms(
            homography: homography,
            gamutMatrix: gamutMat,
            logParams: LogShaderParams(
                from: cfg.logConstants,
                enableGammaAssist: cfg.enableGammaAssist,
                mirrorPreviewX: mirrorX
            ),
            lutDomainMin: lutMin,
            lutDomainMax: lutMax,
            peakingColor: cfg.peakingColor.rgb,
            uvScale: uvScale,
            eisScale: SIMD2<Float>(cropScale, cropScale),
            sourceSize: SIMD2<Float>(Float(sourceWidth), Float(sourceHeight)),
            temporalWeight: temporalWeight,
            zebraThreshold: cfg.zebraThreshold,
            peakingThreshold: 0.22,
            timeSeconds: Float(CACurrentMediaTime() - startTime),
            isFullRange: isFullRange ? 1 : 0,
            useBicubic: useBicubic ? 1 : 0,
            enableLog: useLog ? 1 : 0,
            enableLUT: enableLUT ? 1 : 0,
            lutSize: lutSize,
            enableZebra: cfg.enableZebra ? 1 : 0,
            enablePeaking: cfg.enablePeaking ? 1 : 0,
            enableFalseColor: cfg.enableFalseColor ? 1 : 0,
            isRecordPass: isRecordPass ? 1 : 0,
            useBT2020YCbCr: useBT2020 ? 1 : 0,
            isoDigitalGain: max(cfg.isoDigitalGain, 1.0),
            proMistStrength: (!isRecordPass || cfg.proMistBakeToRecord) ? cfg.proMistLevel.shaderStrength : 0.0,
            _pad1: 0,
            _pad2: 0
        )
    }

    private func makeTexture(
        cache: CVMetalTextureCache,
        pixelBuffer: CVPixelBuffer,
        pixelFormat: MTLPixelFormat,
        width: Int,
        height: Int,
        planeIndex: Int,
        usage: MTLTextureUsage? = nil
    ) -> CVMetalTexture? {
        var cvTexture: CVMetalTexture?
        var attributes: CFDictionary?
        if let usage {
            attributes = [kCVMetalTextureUsage as String: NSNumber(value: usage.rawValue)] as CFDictionary
        }
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            cache,
            pixelBuffer,
            attributes,
            pixelFormat,
            width,
            height,
            planeIndex,
            &cvTexture
        )
        guard status == kCVReturnSuccess else { return nil }
        return cvTexture
    }

    private func aspectFitUVScale(
        sourceWidth: Int,
        sourceHeight: Int,
        drawableSize: CGSize
    ) -> SIMD2<Float> {
        guard sourceWidth > 0, sourceHeight > 0, drawableSize.width > 0, drawableSize.height > 0 else {
            return SIMD2<Float>(1.0, 1.0)
        }
        let srcAspect = Float(sourceWidth) / Float(sourceHeight)
        let viewAspect = Float(drawableSize.width) / Float(drawableSize.height)
        if viewAspect > srcAspect {
            return SIMD2<Float>(viewAspect / srcAspect, 1.0)
        } else {
            return SIMD2<Float>(1.0, srcAspect / viewAspect)
        }
    }
}

// MARK: - MTKViewDelegate (Event-Driven Preview + 320x240 Scopes Pass)

extension MetalPipeline: MTKViewDelegate {
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        view.setNeedsDisplay()
    }

    func draw(in view: MTKView) {
        autoreleasepool {
            guard let cache = previewTextureCache,
                  let renderPassDescriptor = view.currentRenderPassDescriptor,
                  let drawable = view.currentDrawable else {
                return
            }

            stateLock.lock()
            let pixelBuffer = latestPreviewBuffer
            let homography = latestPreviewHomography
            let cropScale = latestPreviewCropScale
            let cfg = renderConfig
            stateLock.unlock()

            guard let commandBuffer = commandQueue.makeCommandBuffer() else { return }
            commandBuffer.label = "OpenGateCam Preview Pass"

            guard let sourceBuffer = pixelBuffer,
                  CVPixelBufferIsPlanar(sourceBuffer),
                  CVPixelBufferGetPlaneCount(sourceBuffer) >= 2 else {
                renderPassDescriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
                renderPassDescriptor.colorAttachments[0].loadAction = .clear
                if let enc = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) {
                    enc.endEncoding()
                }
                commandBuffer.present(drawable)
                commandBuffer.commit()
                return
            }

            let srcWidth = CVPixelBufferGetWidthOfPlane(sourceBuffer, 0)
            let srcHeight = CVPixelBufferGetHeightOfPlane(sourceBuffer, 0)
            let chromaWidth = CVPixelBufferGetWidthOfPlane(sourceBuffer, 1)
            let chromaHeight = CVPixelBufferGetHeightOfPlane(sourceBuffer, 1)

            guard srcWidth > 0, srcHeight > 0,
                  let lumaCVTex = makeTexture(
                      cache: cache, pixelBuffer: sourceBuffer, pixelFormat: .r8Unorm,
                      width: srcWidth, height: srcHeight, planeIndex: 0
                  ),
                  let chromaCVTex = makeTexture(
                      cache: cache, pixelBuffer: sourceBuffer, pixelFormat: .rg8Unorm,
                      width: chromaWidth, height: chromaHeight, planeIndex: 1
                  ),
                  let lumaTexture = CVMetalTextureGetTexture(lumaCVTex),
                  let chromaTexture = CVMetalTextureGetTexture(chromaCVTex) else {
                return
            }

            let isFullRange = CVPixelBufferGetPixelFormatType(sourceBuffer) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            let uvScale = aspectFitUVScale(sourceWidth: srcWidth, sourceHeight: srcHeight, drawableSize: view.drawableSize)
            let enablePreviewLUT = (cfg.lutMode != .off) && (cfg.activeLUT != nil)
            let lutTexture = enablePreviewLUT ? (cfg.activeLUT?.texture ?? dummyLUT3D) : dummyLUT3D

            let isExternalCleanFeed = (view === attachedExternalView)
            var previewUniforms = buildUniforms(
                cfg: cfg,
                homography: homography,
                uvScale: uvScale,
                cropScale: cropScale,
                sourceWidth: srcWidth,
                sourceHeight: srcHeight,
                isFullRange: isFullRange,
                useBicubic: false,
                enableLUT: enablePreviewLUT,
                temporalWeight: 0.0,
                isRecordPass: false
            )
            if isExternalCleanFeed {
                previewUniforms.enableZebra = 0
                previewUniforms.enablePeaking = 0
                previewUniforms.enableFalseColor = 0
            }

            renderPassDescriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
            renderPassDescriptor.colorAttachments[0].loadAction = .clear
            if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) {
                encoder.setRenderPipelineState(bgraPipelineState)
                encoder.setFragmentTexture(lumaTexture, index: 0)
                encoder.setFragmentTexture(chromaTexture, index: 1)
                encoder.setFragmentTexture(lutTexture, index: 2)
                encoder.setFragmentTexture(dummyPrev2D, index: 3)
                encoder.setFragmentBytes(&previewUniforms, length: MemoryLayout<PipelineUniforms>.stride, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                encoder.endEncoding()
            }

            // 320x240 downscaled Scopes pass (~15 Hz, clean signal — main viewfinder only)
            let runScopes = !isExternalCleanFeed && scopesEngine.shouldSampleNow(currentTime: CACurrentMediaTime())
            if runScopes {
                var scopeUniforms = previewUniforms
                scopeUniforms.uvScale = SIMD2<Float>(1.0, 1.0)
                scopeUniforms.isRecordPass = 1
                scopeUniforms.enableZebra = 0
                scopeUniforms.enablePeaking = 0
                scopeUniforms.enableFalseColor = 0

                let scopePass = MTLRenderPassDescriptor()
                scopePass.colorAttachments[0].texture = scopeDownscaleTexture
                scopePass.colorAttachments[0].loadAction = .dontCare
                scopePass.colorAttachments[0].storeAction = .store
                if let scopeEnc = commandBuffer.makeRenderCommandEncoder(descriptor: scopePass) {
                    scopeEnc.setRenderPipelineState(bgraPipelineState)
                    scopeEnc.setFragmentTexture(lumaTexture, index: 0)
                    scopeEnc.setFragmentTexture(chromaTexture, index: 1)
                    scopeEnc.setFragmentTexture(lutTexture, index: 2)
                    scopeEnc.setFragmentTexture(dummyPrev2D, index: 3)
                    scopeEnc.setFragmentBytes(&scopeUniforms, length: MemoryLayout<PipelineUniforms>.stride, index: 0)
                    scopeEnc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                    scopeEnc.endEncoding()
                }
            }

            commandBuffer.present(drawable)
            commandBuffer.addCompletedHandler { [weak self] _ in
                _ = sourceBuffer
                _ = lumaCVTex
                _ = chromaCVTex
                if runScopes, let self {
                    self.scopesEngine.processDownscaledTexture(self.scopeDownscaleTexture)
                }
            }
            commandBuffer.commit()

            previewFrameCounter &+= 1
            if previewFrameCounter % 15 == 0 {
                CVMetalTextureCacheFlush(cache, 0)
            }
        }
    }
}
