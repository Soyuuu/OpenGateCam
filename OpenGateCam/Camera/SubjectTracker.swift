import CoreVideo
import Foundation
import QuartzCore
import Vision

// MARK: - Tracking Result Snapshot (Top-Down Normalized Video Coordinates [0..1])

struct SubjectTrackingState: Equatable, Sendable {
    let normalizedRect: CGRect
    let centerPoint: CGPoint
    let confidence: Float
    let isFaceLocked: Bool
    let isTracking: Bool
}

// MARK: - Hybrid Vision SubjectTracker (Face Auto-Snap + .accurate ANE + Thermal Guardrail)

final class SubjectTracker {
    private let trackingQueue = DispatchQueue(label: "com.opengatecam.vision.tracker", qos: .utility)
    private let lock = NSLock()

    private var sequenceHandler = VNSequenceRequestHandler()
    private var lastObservation: VNDetectedObjectObservation?
    private var smoothedTopDownRect: CGRect?

    private var isActiveFlag = false
    private var isBusy = false
    private var preferAccurateMode = true
    private var pendingFaceSnapPoint: CGPoint?
    private var isFaceLockedFlag = false
    private var lastRunTime: CFTimeInterval = 0
    private var consecutiveMissCount = 0

    var onTrackingUpdate: ((SubjectTrackingState?) -> Void)?

    var isActive: Bool {
        lock.lock()
        let active = isActiveFlag
        lock.unlock()
        return active
    }

    /// Thermal guardrail hook: uses `.accurate` on A13 ANE normally, drops to `.fast` under HOT/CRIT thermal load.
    func setPreferAccurate(_ accurate: Bool) {
        lock.lock()
        preferAccurateMode = accurate
        lock.unlock()
    }

    /// Starts hybrid tracking at a tapped upright normalized video coordinate (`0..1`, top-left origin).
    func startTracking(atNormalizedPoint topDownPoint: CGPoint) {
        let clampedX = min(max(topDownPoint.x, 0.07), 0.93)
        let clampedY = min(max(topDownPoint.y, 0.07), 0.93)

        let boxW: CGFloat = 0.12
        let boxH: CGFloat = 0.16
        let topDownRect = CGRect(
            x: max(0.0, min(1.0 - boxW, clampedX - boxW * 0.5)),
            y: max(0.0, min(1.0 - boxH, clampedY - boxH * 0.5)),
            width: boxW,
            height: boxH
        )

        let visionRect = Self.toVisionRect(topDownRect)
        let initialObservation = VNDetectedObjectObservation(boundingBox: visionRect)

        lock.lock()
        sequenceHandler = VNSequenceRequestHandler()
        lastObservation = initialObservation
        smoothedTopDownRect = topDownRect
        pendingFaceSnapPoint = CGPoint(x: clampedX, y: clampedY)
        isFaceLockedFlag = false
        isActiveFlag = true
        consecutiveMissCount = 0
        lastRunTime = 0
        lock.unlock()

        let initialState = SubjectTrackingState(
            normalizedRect: topDownRect,
            centerPoint: CGPoint(x: clampedX, y: clampedY),
            confidence: 1.0,
            isFaceLocked: false,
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
        smoothedTopDownRect = nil
        pendingFaceSnapPoint = nil
        isFaceLockedFlag = false
        consecutiveMissCount = 0
        lock.unlock()

        DispatchQueue.main.async { [weak self] in
            self?.onTrackingUpdate?(nil)
        }
    }

    /// Processes incoming upright `CVPixelBuffer` (up to ~24 Hz, strictly non-blocking).
    func processPixelBuffer(_ pixelBuffer: CVPixelBuffer) {
        let now = CACurrentMediaTime()

        lock.lock()
        guard isActiveFlag, !isBusy, let observation = lastObservation else {
            lock.unlock()
            return
        }
        let useAccurate = preferAccurateMode
        // ~24 Hz in normal mode (tracks every frame at 24fps!); ~12 Hz under thermal throttle
        let minInterval: CFTimeInterval = useAccurate ? 0.036 : 0.075
        guard now - lastRunTime >= minInterval else {
            lock.unlock()
            return
        }
        lastRunTime = now
        isBusy = true
        let handler = sequenceHandler
        let faceSnapTarget = pendingFaceSnapPoint
        let wasFaceLocked = isFaceLockedFlag
        let prevSmoothRect = smoothedTopDownRect
        pendingFaceSnapPoint = nil
        lock.unlock()

        trackingQueue.async { [weak self] in
            guard let self else { return }

            // 1. On initial tap, quickly check if user tapped a face -> snap box tightly to face!
            if let tapPt = faceSnapTarget {
                if let faceBox = Self.detectFaceNear(point: tapPt, in: pixelBuffer, maxDistance: 0.14) {
                    let topDownFace = Self.toTopDownRect(faceBox)
                    let faceObs = VNDetectedObjectObservation(boundingBox: faceBox)

                    self.lock.lock()
                    self.isBusy = false
                    guard self.isActiveFlag else { self.lock.unlock(); return }
                    self.sequenceHandler = VNSequenceRequestHandler()
                    self.lastObservation = faceObs
                    self.smoothedTopDownRect = topDownFace
                    self.isFaceLockedFlag = true
                    self.consecutiveMissCount = 0
                    self.lock.unlock()

                    let state = SubjectTrackingState(
                        normalizedRect: topDownFace,
                        centerPoint: CGPoint(x: topDownFace.midX, y: topDownFace.midY),
                        confidence: 1.0,
                        isFaceLocked: true,
                        isTracking: true
                    )
                    DispatchQueue.main.async { [weak self] in
                        self?.onTrackingUpdate?(state)
                    }
                    return
                }
            }

            // 2. Run VNTrackObjectRequest (.accurate on A13 ANE, or .fast under thermal throttle)
            let request = VNTrackObjectRequest(detectedObjectObservation: observation)
            request.trackingLevel = useAccurate ? .accurate : .fast

            var updatedObs: VNDetectedObjectObservation?
            do {
                try handler.perform([request], on: pixelBuffer, orientation: .up)
                if let results = request.results as? [VNDetectedObjectObservation],
                   let best = results.first,
                   best.confidence >= 0.15 {
                    updatedObs = best
                }
            } catch {
                updatedObs = nil
            }

            // 3. If tracking a face and temporarily lost, try automatic face re-acquire near last known center
            var reacquiredFace = false
            if updatedObs == nil && wasFaceLocked, let lastRect = prevSmoothRect {
                let lastCenter = CGPoint(x: lastRect.midX, y: lastRect.midY)
                if let faceBox = Self.detectFaceNear(point: lastCenter, in: pixelBuffer, maxDistance: 0.22) {
                    updatedObs = VNDetectedObjectObservation(boundingBox: faceBox)
                    reacquiredFace = true
                }
            }

            self.lock.lock()
            self.isBusy = false
            guard self.isActiveFlag else {
                self.lock.unlock()
                return
            }

            if let found = updatedObs {
                if reacquiredFace {
                    self.sequenceHandler = VNSequenceRequestHandler()
                }
                self.lastObservation = found
                self.consecutiveMissCount = 0

                let rawTopDown = Self.toTopDownRect(found.boundingBox)
                let smoothed: CGRect
                if let prev = self.smoothedTopDownRect, !reacquiredFace {
                    let a: CGFloat = 0.65
                    smoothed = CGRect(
                        x: prev.origin.x * (1 - a) + rawTopDown.origin.x * a,
                        y: prev.origin.y * (1 - a) + rawTopDown.origin.y * a,
                        width: prev.width * (1 - a) + rawTopDown.width * a,
                        height: prev.height * (1 - a) + rawTopDown.height * a
                    )
                } else {
                    smoothed = rawTopDown
                }
                self.smoothedTopDownRect = smoothed
                let faceLocked = self.isFaceLockedFlag
                self.lock.unlock()

                let state = SubjectTrackingState(
                    normalizedRect: smoothed,
                    centerPoint: CGPoint(x: smoothed.midX, y: smoothed.midY),
                    confidence: found.confidence,
                    isFaceLocked: faceLocked,
                    isTracking: true
                )
                DispatchQueue.main.async { [weak self] in
                    self?.onTrackingUpdate?(state)
                }
            } else {
                self.consecutiveMissCount += 1
                // Tolerate up to 14 missed frames (~0.6-0.8s) before releasing lock so momentary blur won't kill tracking
                let lost = self.consecutiveMissCount >= 14
                if lost {
                    self.isActiveFlag = false
                    self.lastObservation = nil
                    self.smoothedTopDownRect = nil
                    self.isFaceLockedFlag = false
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

    // MARK: - Face Auto-Snap Helper

    private static func detectFaceNear(
        point topDownPoint: CGPoint,
        in pixelBuffer: CVPixelBuffer,
        maxDistance: CGFloat
    ) -> CGRect? {
        let faceRequest = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        do {
            try handler.perform([faceRequest])
        } catch {
            return nil
        }

        guard let faces = faceRequest.results, !faces.isEmpty else { return nil }

        // First check if tap lies directly inside any detected face box
        for face in faces {
            let td = toTopDownRect(face.boundingBox)
            if td.insetBy(dx: -0.02, dy: -0.02).contains(topDownPoint) {
                return face.boundingBox
            }
        }

        // Otherwise pick the closest face within maxDistance
        var bestBox: CGRect?
        var bestDist = maxDistance
        for face in faces {
            let td = toTopDownRect(face.boundingBox)
            let dist = hypot(td.midX - topDownPoint.x, td.midY - topDownPoint.y)
            if dist < bestDist {
                bestDist = dist
                bestBox = face.boundingBox
            }
        }
        return bestBox
    }

    private static func toVisionRect(_ topDown: CGRect) -> CGRect {
        CGRect(
            x: topDown.origin.x,
            y: 1.0 - topDown.origin.y - topDown.height,
            width: topDown.width,
            height: topDown.height
        )
    }

    private static func toTopDownRect(_ visionRect: CGRect) -> CGRect {
        CGRect(
            x: max(0.0, min(1.0, visionRect.origin.x)),
            y: max(0.0, min(1.0, 1.0 - visionRect.origin.y - visionRect.height)),
            width: max(0.04, min(1.0, visionRect.width)),
            height: max(0.04, min(1.0, visionRect.height))
        )
    }
}
