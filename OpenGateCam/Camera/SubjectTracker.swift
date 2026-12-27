import CoreVideo
import Foundation
import QuartzCore
import Vision

// MARK: - Tracking Result Snapshot (Top-Down Normalized Video Coordinates [0..1])

struct SubjectTrackingState: Equatable, Sendable {
    /// Normalized bounding box in top-down upright video frame coordinates (`0..1`, origin top-left).
    let normalizedRect: CGRect
    /// Normalized center point in top-down upright video frame coordinates (`0..1`, origin top-left).
    let centerPoint: CGPoint
    let confidence: Float
    let isTracking: Bool
}

// MARK: - SubjectTracker (Lightweight ~15 Hz Apple Vision VNTrackObjectRequest)

final class SubjectTracker {
    private let trackingQueue = DispatchQueue(label: "com.opengatecam.vision.tracker", qos: .utility)
    private let lock = NSLock()

    private var sequenceHandler = VNSequenceRequestHandler()
    private var lastObservation: VNDetectedObjectObservation?
    private var isActiveFlag = false
    private var isBusy = false
    private var lastRunTime: CFTimeInterval = 0
    private var consecutiveMissCount = 0

    var onTrackingUpdate: ((SubjectTrackingState?) -> Void)?

    var isActive: Bool {
        lock.lock()
        let active = isActiveFlag
        lock.unlock()
        return active
    }

    /// Begins tracking around a tapped point in top-down normalized video coordinates (`0..1`, origin top-left).
    func startTracking(atNormalizedPoint topDownPoint: CGPoint) {
        let clampedX = min(max(topDownPoint.x, 0.08), 0.92)
        let clampedY = min(max(topDownPoint.y, 0.08), 0.92)

        let boxW: CGFloat = 0.14
        let boxH: CGFloat = 0.18
        let topDownRect = CGRect(
            x: max(0.0, min(1.0 - boxW, clampedX - boxW * 0.5)),
            y: max(0.0, min(1.0 - boxH, clampedY - boxH * 0.5)),
            width: boxW,
            height: boxH
        )

        // Convert top-down UI rect -> Vision bottom-left normalized rect
        let visionRect = CGRect(
            x: topDownRect.origin.x,
            y: 1.0 - topDownRect.origin.y - topDownRect.height,
            width: topDownRect.width,
            height: topDownRect.height
        )

        let initialObservation = VNDetectedObjectObservation(boundingBox: visionRect)

        lock.lock()
        sequenceHandler = VNSequenceRequestHandler()
        lastObservation = initialObservation
        isActiveFlag = true
        consecutiveMissCount = 0
        lastRunTime = 0
        lock.unlock()

        let initialState = SubjectTrackingState(
            normalizedRect: topDownRect,
            centerPoint: CGPoint(x: clampedX, y: clampedY),
            confidence: 1.0,
            isTracking: true
        )
        DispatchQueue.main.async { [weak self] in
            self?.onTrackingUpdate?(initialState)
        }
    }

    func stopTracking() {
        lock.lock()
        isActiveFlag = false
        lastObservation = nil
        consecutiveMissCount = 0
        lock.unlock()

        DispatchQueue.main.async { [weak self] in
            self?.onTrackingUpdate?(nil)
        }
    }

    /// Feeds incoming upright `CVPixelBuffer` from `videoDataQueue` (throttled to ~15 Hz, non-blocking).
    func processPixelBuffer(_ pixelBuffer: CVPixelBuffer) {
        let now = CACurrentMediaTime()

        lock.lock()
        guard isActiveFlag, !isBusy, let observation = lastObservation else {
            lock.unlock()
            return
        }
        guard now - lastRunTime >= 0.066 else { // ~15 Hz cap for A13 thermal safety
            lock.unlock()
            return
        }
        lastRunTime = now
        isBusy = true
        let handler = sequenceHandler
        lock.unlock()

        trackingQueue.async { [weak self] in
            guard let self else { return }

            let request = VNTrackObjectRequest(detectedObjectObservation: observation)
            request.trackingLevel = .fast

            var updatedObs: VNDetectedObjectObservation?
            do {
                try handler.perform([request], on: pixelBuffer, orientation: .up)
                if let results = request.results as? [VNDetectedObjectObservation],
                   let best = results.first,
                   best.confidence >= 0.25 {
                    updatedObs = best
                }
            } catch {
                updatedObs = nil
            }

            self.lock.lock()
            self.isBusy = false
            guard self.isActiveFlag else {
                self.lock.unlock()
                return
            }

            if let found = updatedObs {
                self.lastObservation = found
                self.consecutiveMissCount = 0
                self.lock.unlock()

                // Vision bottom-left -> UI top-down normalized coordinates
                let vb = found.boundingBox
                let topDownRect = CGRect(
                    x: max(0.0, min(1.0, vb.origin.x)),
                    y: max(0.0, min(1.0, 1.0 - vb.origin.y - vb.height)),
                    width: max(0.04, min(1.0, vb.width)),
                    height: max(0.04, min(1.0, vb.height))
                )
                let center = CGPoint(x: topDownRect.midX, y: topDownRect.midY)
                let state = SubjectTrackingState(
                    normalizedRect: topDownRect,
                    centerPoint: center,
                    confidence: found.confidence,
                    isTracking: true
                )
                DispatchQueue.main.async { [weak self] in
                    self?.onTrackingUpdate?(state)
                }
            } else {
                self.consecutiveMissCount += 1
                let lost = self.consecutiveMissCount >= 6
                if lost {
                    self.isActiveFlag = false
                    self.lastObservation = nil
                }
                self.lock.unlock()

                if lost {
                    DispatchQueue.main.async { [weak self] in
                        self?.onTrackingUpdate?(nil)
                    }
                }
            }
        }
    }
}
