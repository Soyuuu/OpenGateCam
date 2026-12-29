import MetalKit
import SwiftUI
import UIKit

// MARK: - Clean External Monitor Output (Lightning-to-HDMI / AirPlay Director Feed — Zero HUD)

@MainActor
final class ExternalMonitorManager: ObservableObject {
    @Published private(set) var isExternalConnected: Bool = false

    private var externalWindow: UIWindow?
    private weak var pipeline: MetalPipeline?
    private var observers: [NSObjectProtocol] = []

    func startObserving(pipeline: MetalPipeline) {
        self.pipeline = pipeline
        teardownObservers()

        let nc = NotificationCenter.default
        let connectObs = nc.addObserver(
            forName: UIScene.willConnectNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshExternalDisplay()
            }
        }
        let disconnectObs = nc.addObserver(
            forName: UIScene.didDisconnectNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshExternalDisplay()
            }
        }
        observers = [connectObs, disconnectObs]
        refreshExternalDisplay()
    }

    deinit {
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    private func teardownObservers() {
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
        observers.removeAll()
    }

    func refreshExternalDisplay() {
        guard let pipeline else { return }

        // Look for an external UIWindowScene (non-application / external display role on iOS 17+)
        let externalScene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { scene in
                scene.session.role == .windowExternalDisplayNonInteractive
            }

        guard let scene = externalScene else {
            detachExternalWindow()
            return
        }

        if externalWindow?.windowScene === scene {
            isExternalConnected = true
            return
        }

        let mtkView = MTKView(frame: scene.coordinateSpace.bounds, device: pipeline.device)
        mtkView.colorPixelFormat = .bgra8Unorm
        mtkView.framebufferOnly = false
        mtkView.isPaused = true
        mtkView.enableSetNeedsDisplay = true
        mtkView.autoResizeDrawable = true
        mtkView.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        mtkView.backgroundColor = .black
        mtkView.delegate = pipeline
        mtkView.autoresizingMask = [.flexibleWidth, .flexibleHeight]

        let vc = UIViewController()
        vc.view.backgroundColor = .black
        vc.view.addSubview(mtkView)
        mtkView.frame = vc.view.bounds

        let win = UIWindow(windowScene: scene)
        win.rootViewController = vc
        win.isHidden = false

        externalWindow = win
        pipeline.attachExternalView(mtkView)
        pipeline.requestPreviewRedraw()
        isExternalConnected = true
    }

    private func detachExternalWindow() {
        pipeline?.attachExternalView(nil)
        externalWindow?.isHidden = true
        externalWindow = nil
        isExternalConnected = false
    }
}
