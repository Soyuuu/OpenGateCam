import MetalKit
import SwiftUI
import UIKit

// MARK: - ScaledMetalView (Explicit Drawable Resolution Cap: 360p / 720p / 1080p / Max)

final class ScaledMetalView: MTKView {
    var resolutionOption: ViewfinderResolutionOption = .p720 {
        didSet {
            if oldValue != resolutionOption {
                updateScaledDrawableSize()
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateScaledDrawableSize()
    }

    func updateScaledDrawableSize() {
        let boundsSize = bounds.size
        guard boundsSize.width > 1, boundsSize.height > 1 else { return }

        let nativeScale = window?.screen.scale ?? UIScreen.main.scale
        let nativeW = boundsSize.width * nativeScale
        let nativeH = boundsSize.height * nativeScale

        let targetSize: CGSize
        if let maxShortEdge = resolutionOption.maxShortEdgePixels {
            let shortEdge = min(nativeW, nativeH)
            if shortEdge > maxShortEdge {
                let ratio = maxShortEdge / shortEdge
                targetSize = CGSize(
                    width: max(2, (nativeW * ratio).rounded()),
                    height: max(2, (nativeH * ratio).rounded())
                )
            } else {
                targetSize = CGSize(width: nativeW.rounded(), height: nativeH.rounded())
            }
        } else {
            targetSize = CGSize(width: nativeW.rounded(), height: nativeH.rounded())
        }

        if drawableSize != targetSize {
            drawableSize = targetSize
        }
    }
}

// MARK: - SwiftUI Wrapper (Event-Driven Zero-Judder Rendering)

struct MetalPreviewView: UIViewRepresentable {
    let pipeline: MetalPipeline
    let resolution: ViewfinderResolutionOption

    func makeUIView(context: Context) -> ScaledMetalView {
        let view = ScaledMetalView(frame: .zero, device: pipeline.device)
        view.delegate = pipeline
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = true
        // Event-driven: draw strictly once per incoming camera frame (eliminates 3:2 judder & halves GPU heat!)
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.autoResizeDrawable = false
        view.resolutionOption = resolution
        view.backgroundColor = .black
        view.isOpaque = true
        pipeline.attachPreviewView(view)
        return view
    }

    func updateUIView(_ uiView: ScaledMetalView, context: Context) {
        uiView.resolutionOption = resolution
        uiView.updateScaledDrawableSize()
    }
}
