import CoreVideo
import Foundation
import Metal
import MetalKit
import simd

// MARK: - Shared Shader Uniforms (Must match Shaders.metal byte-for-byte)

struct RenderUniforms {
    var homography: simd_float3x3
    var uvScale: SIMD2<Float>
    var uvOffset: SIMD2<Float>
    var sourceSize: SIMD2<Float>
    var isFullRange: UInt32
    var useBicubic: UInt32

    static func identity(
        sourceWidth: Int,
        sourceHeight: Int,
        isFullRange: Bool,
        useBicubic: Bool,
        uvScale: SIMD2<Float> = SIMD2<Float>(1.0, 1.0)
    ) -> RenderUniforms {
        RenderUniforms(
            homography: matrix_identity_float3x3,
            uvScale: uvScale,
            uvOffset: SIMD2<Float>(0.0, 0.0),
            sourceSize: SIMD2<Float>(Float(sourceWidth), Float(sourceHeight)),
            isFullRange: isFullRange ? 1 : 0,
            useBicubic: useBicubic ? 1 : 0
        )
    }
}

// MARK: - MetalPipeline (Single-Pass, Zero-Copy CVMetalTextureCache)

final class MetalPipeline: NSObject {
    let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let renderPipelineState: MTLRenderPipelineState
    private var previewTextureCache: CVMetalTextureCache?
    private var recordTextureCache: CVMetalTextureCache?

    private let previewLock = NSLock()
    private var latestPreviewBuffer: CVPixelBuffer?

    private var recordFrameCounter: UInt64 = 0
    private var previewFrameCounter: UInt64 = 0

    override init() {
        guard let metalDevice = MTLCreateSystemDefaultDevice() else {
            fatalError("OpenGateCam requires a Metal-capable iOS device.")
        }
        guard let queue = metalDevice.makeCommandQueue() else {
            fatalError("Failed to create Metal command queue.")
        }
        guard let library = metalDevice.makeDefaultLibrary(),
              let vertexFn = library.makeFunction(name: "fullscreenVertex"),
              let fragmentFn = library.makeFunction(name: "passthroughYCbCrFragment") else {
            fatalError("Failed to load OpenGateCam Metal shaders.")
        }

        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.label = "OpenGateCam Single-Pass YCbCr Pipeline"
        descriptor.vertexFunction = vertexFn
        descriptor.fragmentFunction = fragmentFn
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm

        let pipelineState: MTLRenderPipelineState
        do {
            pipelineState = try metalDevice.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            fatalError("Failed to compile Metal render pipeline state: \(error)")
        }

        self.device = metalDevice
        self.commandQueue = queue
        self.renderPipelineState = pipelineState

        super.init()

        var pCache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, metalDevice, nil, &pCache)
        self.previewTextureCache = pCache

        var rCache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, metalDevice, nil, &rCache)
        self.recordTextureCache = rCache
    }

    // MARK: - Preview Frame Ingestion

    func updatePreviewPixelBuffer(_ pixelBuffer: CVPixelBuffer) {
        previewLock.lock()
        latestPreviewBuffer = pixelBuffer
        previewLock.unlock()
    }

    func clearPreviewBuffer() {
        previewLock.lock()
        latestPreviewBuffer = nil
        previewLock.unlock()
    }

    // MARK: - Zero-Copy Record Pass (Camera YCbCr -> Pooled BGRA Output Buffer)

    /// Executes a single-pass GPU render from a camera YCbCr `CVPixelBuffer` directly into
    /// an `AVAssetWriterInputPixelBufferAdaptor` pooled `CVPixelBuffer` (4K / 3K / 2K / Native).
    func renderForRecording(
        sourceBuffer: CVPixelBuffer,
        destinationBuffer: CVPixelBuffer
    ) -> Bool {
        guard let cache = recordTextureCache,
              CVPixelBufferIsPlanar(sourceBuffer),
              CVPixelBufferGetPlaneCount(sourceBuffer) >= 2 else { return false }

        let srcWidth = CVPixelBufferGetWidthOfPlane(sourceBuffer, 0)
        let srcHeight = CVPixelBufferGetHeightOfPlane(sourceBuffer, 0)
        let chromaWidth = CVPixelBufferGetWidthOfPlane(sourceBuffer, 1)
        let chromaHeight = CVPixelBufferGetHeightOfPlane(sourceBuffer, 1)

        let dstWidth = CVPixelBufferGetWidth(destinationBuffer)
        let dstHeight = CVPixelBufferGetHeight(destinationBuffer)

        guard srcWidth > 0, srcHeight > 0, dstWidth > 0, dstHeight > 0 else { return false }

        guard let lumaCVTex = makeTexture(
            cache: cache,
            pixelBuffer: sourceBuffer,
            pixelFormat: .r8Unorm,
            width: srcWidth,
            height: srcHeight,
            planeIndex: 0
        ),
        let chromaCVTex = makeTexture(
            cache: cache,
            pixelBuffer: sourceBuffer,
            pixelFormat: .rg8Unorm,
            width: chromaWidth,
            height: chromaHeight,
            planeIndex: 1
        ),
        let destCVTex = makeTexture(
            cache: cache,
            pixelBuffer: destinationBuffer,
            pixelFormat: .bgra8Unorm,
            width: dstWidth,
            height: dstHeight,
            planeIndex: 0
        ),
        let lumaTexture = CVMetalTextureGetTexture(lumaCVTex),
        let chromaTexture = CVMetalTextureGetTexture(chromaCVTex),
        let destTexture = CVMetalTextureGetTexture(destCVTex) else {
            return false
        }

        guard let commandBuffer = commandQueue.makeCommandBuffer() else { return false }
        commandBuffer.label = "OpenGateCam Record Pass"

        let renderPass = MTLRenderPassDescriptor()
        renderPass.colorAttachments[0].texture = destTexture
        renderPass.colorAttachments[0].loadAction = .dontCare
        renderPass.colorAttachments[0].storeAction = .store

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPass) else {
            return false
        }

        let isFullRange = CVPixelBufferGetPixelFormatType(sourceBuffer) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let needsScale = (srcWidth != dstWidth) || (srcHeight != dstHeight)
        var uniforms = RenderUniforms.identity(
            sourceWidth: srcWidth,
            sourceHeight: srcHeight,
            isFullRange: isFullRange,
            useBicubic: needsScale
        )

        encoder.setRenderPipelineState(renderPipelineState)
        encoder.setFragmentTexture(lumaTexture, index: 0)
        encoder.setFragmentTexture(chromaTexture, index: 1)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<RenderUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()

        commandBuffer.commit()
        // Synchronous completion on serial videoDataQueue guarantees strict PTS ordering
        // and prevents multi-frame GPU backlog on 4 GB RAM (iPhone 11 Pro).
        commandBuffer.waitUntilCompleted()

        // Keep CVMetalTexture wrappers alive until GPU finishes reading/writing IOSurfaces.
        withExtendedLifetime((lumaCVTex, chromaCVTex, destCVTex)) {}

        recordFrameCounter &+= 1
        if recordFrameCounter % 8 == 0 {
            CVMetalTextureCacheFlush(cache, 0)
        }

        return commandBuffer.status == .completed
    }

    // MARK: - Helpers

    private func makeTexture(
        cache: CVMetalTextureCache,
        pixelBuffer: CVPixelBuffer,
        pixelFormat: MTLPixelFormat,
        width: Int,
        height: Int,
        planeIndex: Int
    ) -> CVMetalTexture? {
        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            cache,
            pixelBuffer,
            nil,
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
            // Pillarbox (black bars left & right for 4:3 Open Gate on 19.5:9 screen)
            return SIMD2<Float>(viewAspect / srcAspect, 1.0)
        } else {
            // Letterbox (black bars top & bottom)
            return SIMD2<Float>(1.0, srcAspect / viewAspect)
        }
    }
}

// MARK: - MTKViewDelegate (Zero-Copy Live Preview)

extension MetalPipeline: MTKViewDelegate {
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        // Aspect-fit scale is computed dynamically on each draw call.
    }

    func draw(in view: MTKView) {
        autoreleasepool {
            guard let cache = previewTextureCache,
                  let renderPassDescriptor = view.currentRenderPassDescriptor,
                  let drawable = view.currentDrawable else {
                return
            }

            previewLock.lock()
            let pixelBuffer = latestPreviewBuffer
            previewLock.unlock()

            guard let commandBuffer = commandQueue.makeCommandBuffer() else { return }
            commandBuffer.label = "OpenGateCam Preview Pass"

            guard let sourceBuffer = pixelBuffer else {
                // Clear screen to black before the first camera frame arrives.
                renderPassDescriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
                renderPassDescriptor.colorAttachments[0].loadAction = .clear
                if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) {
                    encoder.endEncoding()
                }
                commandBuffer.present(drawable)
                commandBuffer.commit()
                return
            }

            guard CVPixelBufferIsPlanar(sourceBuffer),
                  CVPixelBufferGetPlaneCount(sourceBuffer) >= 2 else {
                return
            }

            let srcWidth = CVPixelBufferGetWidthOfPlane(sourceBuffer, 0)
            let srcHeight = CVPixelBufferGetHeightOfPlane(sourceBuffer, 0)
            let chromaWidth = CVPixelBufferGetWidthOfPlane(sourceBuffer, 1)
            let chromaHeight = CVPixelBufferGetHeightOfPlane(sourceBuffer, 1)

            guard srcWidth > 0, srcHeight > 0,
                  let lumaCVTex = makeTexture(
                      cache: cache,
                      pixelBuffer: sourceBuffer,
                      pixelFormat: .r8Unorm,
                      width: srcWidth,
                      height: srcHeight,
                      planeIndex: 0
                  ),
                  let chromaCVTex = makeTexture(
                      cache: cache,
                      pixelBuffer: sourceBuffer,
                      pixelFormat: .rg8Unorm,
                      width: chromaWidth,
                      height: chromaHeight,
                      planeIndex: 1
                  ),
                  let lumaTexture = CVMetalTextureGetTexture(lumaCVTex),
                  let chromaTexture = CVMetalTextureGetTexture(chromaCVTex) else {
                return
            }

            renderPassDescriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
            renderPassDescriptor.colorAttachments[0].loadAction = .clear

            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else {
                return
            }

            let isFullRange = CVPixelBufferGetPixelFormatType(sourceBuffer) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            let uvScale = aspectFitUVScale(
                sourceWidth: srcWidth,
                sourceHeight: srcHeight,
                drawableSize: view.drawableSize
            )

            var uniforms = RenderUniforms.identity(
                sourceWidth: srcWidth,
                sourceHeight: srcHeight,
                isFullRange: isFullRange,
                useBicubic: false,
                uvScale: uvScale
            )

            encoder.setRenderPipelineState(renderPipelineState)
            encoder.setFragmentTexture(lumaTexture, index: 0)
            encoder.setFragmentTexture(chromaTexture, index: 1)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<RenderUniforms>.stride, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()

            commandBuffer.present(drawable)
            // Keep CVPixelBuffer and CVMetalTexture wrappers retained until GPU finishes preview pass.
            commandBuffer.addCompletedHandler { _ in
                _ = sourceBuffer
                _ = lumaCVTex
                _ = chromaCVTex
            }
            commandBuffer.commit()

            previewFrameCounter &+= 1
            if previewFrameCounter % 15 == 0 {
                CVMetalTextureCacheFlush(cache, 0)
            }
        }
    }
}
