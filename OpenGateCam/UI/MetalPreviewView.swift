import MetalKit
import SwiftUI

struct MetalPreviewView: UIViewRepresentable {
    let pipeline: MetalPipeline
    let preferredFPS: Int

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: pipeline.device)
        view.delegate = pipeline
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = true
        view.isPaused = false
        view.enableSetNeedsDisplay = false
        view.preferredFramesPerSecond = preferredFPS
        view.backgroundColor = .black
        view.isOpaque = true
        view.autoResizeDrawable = true
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        if uiView.preferredFramesPerSecond != preferredFPS {
            uiView.preferredFramesPerSecond = preferredFPS
        }
    }
}
