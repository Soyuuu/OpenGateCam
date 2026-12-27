import SwiftUI

// MARK: - Viewport Frame Guides Overlay (Rule of Thirds, 2.39:1, 16:9, 1:1, 9:16)

struct FrameGuidesOverlayView: View {
    let guide: FrameGuideOption
    let sourceAspectRatio: CGFloat

    var body: some View {
        GeometryReader { geo in
            if guide != .off {
                let videoRect = fittedVideoRect(in: geo.size, videoAspect: max(0.5, sourceAspectRatio))
                ZStack {
                    switch guide {
                    case .off:
                        EmptyView()
                    case .ruleOfThirds:
                        ruleOfThirdsOverlay(in: videoRect)
                    case .scope239:
                        aspectMaskOverlay(in: videoRect, targetAspect: 2.39)
                    case .widescreen16x9:
                        aspectMaskOverlay(in: videoRect, targetAspect: 16.0 / 9.0)
                    case .square1x1:
                        aspectMaskOverlay(in: videoRect, targetAspect: 1.0)
                    case .vertical9x16:
                        aspectMaskOverlay(in: videoRect, targetAspect: 9.0 / 16.0)
                    }
                }
                .allowsHitTesting(false)
            }
        }
    }

    private func ruleOfThirdsOverlay(in rect: CGRect) -> some View {
        Path { path in
            // Vertical thirds
            for i in 1...2 {
                let x = rect.minX + rect.width * CGFloat(i) / 3.0
                path.move(to: CGPoint(x: x, y: rect.minY))
                path.addLine(to: CGPoint(x: x, y: rect.maxY))
            }
            // Horizontal thirds
            for i in 1...2 {
                let y = rect.minY + rect.height * CGFloat(i) / 3.0
                path.move(to: CGPoint(x: rect.minX, y: y))
                path.addLine(to: CGPoint(x: rect.maxX, y: y))
            }
        }
        .stroke(Color.white.opacity(0.32), lineWidth: 0.75)
    }

    private func aspectMaskOverlay(in rect: CGRect, targetAspect: CGFloat) -> some View {
        let guideRect = fittedVideoRect(in: rect.size, videoAspect: targetAspect)
            .offsetBy(dx: rect.minX, dy: rect.minY)

        return ZStack {
            // Subtle letterbox/pillarbox dimming outside frame guide
            Path { path in
                path.addRect(rect)
                path.addRect(guideRect)
            }
            .fill(Color.black.opacity(0.45), style: FillStyle(eoFill: true))

            Rectangle()
                .path(in: guideRect)
                .stroke(Color.white.opacity(0.65), lineWidth: 1.0)
        }
    }

    private func fittedVideoRect(in container: CGSize, videoAspect: CGFloat) -> CGRect {
        guard container.width > 0, container.height > 0 else { return .zero }
        let containerAspect = container.width / container.height
        if containerAspect > videoAspect {
            let h = container.height
            let w = h * videoAspect
            return CGRect(x: (container.width - w) * 0.5, y: 0, width: w, height: h)
        } else {
            let w = container.width
            let h = w / videoAspect
            return CGRect(x: 0, y: (container.height - h) * 0.5, width: w, height: h)
        }
    }
}

// MARK: - Blackmagic Bottom-Left Scopes Widget (Histogram / Waveform / RGB Parade)

struct ScopesOverlayView: View {
    let scopeType: ScopeType
    let data: ScopeFrameData
    let profileLabel: String
    let onTapCycle: () -> Void

    var body: some View {
        Button(action: onTapCycle) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(profileLabel)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundColor(.white.opacity(0.88))
                    if scopeType != .histogram && scopeType != .off {
                        Text(scopeType.label.uppercased())
                            .font(.system(size: 8, weight: .bold, design: .monospaced))
                            .foregroundColor(.cyan)
                    }
                }

                if scopeType != .off {
                    HStack(alignment: .bottom, spacing: 4) {
                        scopeCanvas
                            .frame(width: 118, height: 48)
                            .background(Color.black.opacity(0.55))
                            .overlay(
                                Rectangle()
                                    .stroke(Color.white.opacity(0.32), lineWidth: 0.75)
                            )

                        // Blackmagic-style vertical exposure / highlight clip bar
                        verticalPeakBar
                    }
                } else {
                    Text("SCOPES OFF")
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.45))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.45))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
            }
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var scopeCanvas: some View {
        switch scopeType {
        case .histogram:
            histogramCanvas
        case .waveform:
            waveformCanvas
        case .rgbParade:
            rgbParadeCanvas
        case .off:
            EmptyView()
        }
    }

    private var histogramCanvas: some View {
        Canvas { context, size in
            drawHistogramCurve(bins: data.redBins, color: Color.red.opacity(0.55), context: &context, size: size)
            drawHistogramCurve(bins: data.greenBins, color: Color.green.opacity(0.50), context: &context, size: size)
            drawHistogramCurve(bins: data.blueBins, color: Color.blue.opacity(0.55), context: &context, size: size)
            drawHistogramLine(bins: data.lumaBins, color: Color.white.opacity(0.75), context: &context, size: size)
        }
    }

    private func drawHistogramCurve(
        bins: [Float],
        color: Color,
        context: inout GraphicsContext,
        size: CGSize
    ) {
        guard bins.count > 1 else { return }
        var path = Path()
        let stepX = size.width / CGFloat(bins.count - 1)
        path.move(to: CGPoint(x: 0, y: size.height))
        for (i, val) in bins.enumerated() {
            let x = CGFloat(i) * stepX
            let y = size.height * (1.0 - CGFloat(min(max(val, 0), 1)))
            path.addLine(to: CGPoint(x: x, y: y))
        }
        path.addLine(to: CGPoint(x: size.width, y: size.height))
        path.closeSubpath()
        context.fill(path, with: .color(color))
    }

    private func drawHistogramLine(
        bins: [Float],
        color: Color,
        context: inout GraphicsContext,
        size: CGSize
    ) {
        guard bins.count > 1 else { return }
        var path = Path()
        let stepX = size.width / CGFloat(bins.count - 1)
        for (i, val) in bins.enumerated() {
            let x = CGFloat(i) * stepX
            let y = size.height * (1.0 - CGFloat(min(max(val, 0), 1)))
            if i == 0 {
                path.move(to: CGPoint(x: x, y: y))
            } else {
                path.addLine(to: CGPoint(x: x, y: y))
            }
        }
        context.stroke(path, with: .color(color), lineWidth: 0.9)
    }

    private var waveformCanvas: some View {
        Canvas { context, size in
            let cols = 64
            let rows = 32
            let cellW = size.width / CGFloat(cols)
            let cellH = size.height / CGFloat(rows)

            // Reference IRE lines (25%, 50%, 75%)
            for frac in [0.25, 0.5, 0.75] {
                let y = size.height * CGFloat(1.0 - frac)
                var line = Path()
                line.move(to: CGPoint(x: 0, y: y))
                line.addLine(to: CGPoint(x: size.width, y: y))
                context.stroke(line, with: .color(Color.white.opacity(0.15)), lineWidth: 0.5)
            }

            for r in 0..<rows {
                for c in 0..<cols {
                    let intensity = data.waveformGrid[r * cols + c]
                    guard intensity > 0.04 else { continue }
                    let rect = CGRect(
                        x: CGFloat(c) * cellW,
                        y: size.height - CGFloat(r + 1) * cellH,
                        width: max(1.2, cellW),
                        height: max(1.2, cellH)
                    )
                    context.fill(
                        Path(rect),
                        with: .color(Color.green.opacity(Double(min(1.0, intensity * 1.4))))
                    )
                }
            }
        }
    }

    private var rgbParadeCanvas: some View {
        Canvas { context, size in
            let cols = 32
            let rows = 32
            let thirdW = size.width / 3.0
            let cellW = thirdW / CGFloat(cols)
            let cellH = size.height / CGFloat(rows)

            let channels: [([Float], Color, CGFloat)] = [
                (data.paradeR, .red, 0),
                (data.paradeG, .green, thirdW),
                (data.paradeB, Color(red: 0.25, green: 0.55, blue: 1.0), thirdW * 2.0)
            ]

            for (grid, color, xOffset) in channels {
                for r in 0..<rows {
                    for c in 0..<cols {
                        let v = grid[r * cols + c]
                        guard v > 0.04 else { continue }
                        let rect = CGRect(
                            x: xOffset + CGFloat(c) * cellW,
                            y: size.height - CGFloat(r + 1) * cellH,
                            width: max(1.0, cellW),
                            height: max(1.0, cellH)
                        )
                        context.fill(Path(rect), with: .color(color.opacity(Double(min(1.0, v * 1.5)))))
                    }
                }
            }
        }
    }

    private var verticalPeakBar: some View {
        VStack(spacing: 1.5) {
            ForEach(0..<4, id: \.self) { segment in
                // Top segment = clip (>0.92), descending
                let threshold = Float(3 - segment) * 0.25 + 0.12
                let lit = data.peakLumaPercent >= threshold
                let segColor: Color = (segment == 0 && data.peakLumaPercent > 0.94)
                    ? .red
                    : (lit ? Color.white.opacity(0.85) : Color.clear)

                Rectangle()
                    .fill(segColor)
                    .frame(width: 5, height: 10)
                    .overlay(
                        Rectangle()
                            .stroke(Color.white.opacity(0.45), lineWidth: 0.6)
                    )
            }
        }
    }
}

// MARK: - Live Hardware EV Light Meter Bar (Near Monitor Scope, -3 .. 0 .. +3 EV)

struct EVMeterBarView: View {
    let evOffset: Float

    private var clampedEV: Float {
        min(max(evOffset, -3.0), 3.0)
    }

    private var meterColor: Color {
        let absEV = abs(evOffset)
        if absEV >= 1.8 { return .red }
        if absEV >= 0.8 { return .yellow }
        return Color(red: 0.25, green: 0.92, blue: 0.35)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text("EV")
                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.65))
                Text(String(format: "%+.1f", evOffset))
                    .font(.system(size: 9.5, weight: .heavy, design: .monospaced))
                    .foregroundColor(meterColor)
                Spacer(minLength: 0)
                if abs(evOffset) >= 2.0 {
                    Text(evOffset > 0 ? "OVER" : "UNDER")
                        .font(.system(size: 7.5, weight: .heavy, design: .monospaced))
                        .foregroundColor(.red)
                }
            }
            .frame(width: 126)

            // Scale ticks (-3, -2, -1, 0, +1, +2, +3) with live moving needle
            GeometryReader { geo in
                let w = geo.size.width
                let normalized = CGFloat((clampedEV + 3.0) / 6.0)
                let needleX = max(2, min(w - 2, w * normalized))
                let centerX = w * 0.5

                ZStack(alignment: .leading) {
                    // Track baseline
                    Rectangle()
                        .fill(Color.white.opacity(0.18))
                        .frame(height: 2)
                        .offset(y: 0)

                    // Offset fill from center (0 EV) to current reading
                    let fillX = min(centerX, needleX)
                    let fillW = abs(needleX - centerX)
                    Rectangle()
                        .fill(meterColor.opacity(0.85))
                        .frame(width: max(1, fillW), height: 3.5)
                        .offset(x: fillX)

                    // Major & minor ticks (-3 .. +3)
                    HStack(spacing: 0) {
                        ForEach(0..<13, id: \.self) { idx in
                            let isCenter = (idx == 6)
                            let isMajor = (idx % 2 == 0)
                            Rectangle()
                                .fill(isCenter ? Color.white : Color.white.opacity(isMajor ? 0.55 : 0.25))
                                .frame(width: isCenter ? 1.4 : 0.8, height: isCenter ? 9 : (isMajor ? 6 : 4))
                            if idx < 12 { Spacer(minLength: 0) }
                        }
                    }

                    // Live pointer marker
                    Rectangle()
                        .fill(meterColor)
                        .frame(width: 2.5, height: 10)
                        .offset(x: needleX - 1.25)
                }
            }
            .frame(width: 126, height: 11)

            HStack {
                Text("-3")
                Spacer()
                Text("-2")
                Spacer()
                Text("-1")
                Spacer()
                Text("0").foregroundColor(.white)
                Spacer()
                Text("+1")
                Spacer()
                Text("+2")
                Spacer()
                Text("+3")
            }
            .font(.system(size: 7, weight: .semibold, design: .monospaced))
            .foregroundColor(.white.opacity(0.55))
            .frame(width: 126)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(Color.black.opacity(0.58))
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .stroke(Color.white.opacity(0.18), lineWidth: 0.6)
        )
    }
}
