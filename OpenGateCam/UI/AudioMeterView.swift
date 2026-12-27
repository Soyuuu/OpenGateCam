import SwiftUI

// MARK: - Blackmagic Bottom-Right Stereo Audio VU Meter (L / R dBFS + Clip Alert)

struct AudioMeterView: View {
    let micName: String
    let levels: AudioMeterLevels
    let onTap: () -> Void

    private let dbScaleLabels: [(String, CGFloat)] = [
        ("-45", 0.00),
        ("-30", 0.22),
        ("-20", 0.42),
        ("-10", 0.65),
        ("-6",  0.76),
        ("-3",  0.85),
        ("0",   0.92),
        ("3",   1.00)
    ]

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Text(micName)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.white.opacity(0.9))
                        .lineLimit(1)

                    Text(levels.channelCount >= 2 ? "ST" : "1CH")
                        .font(.system(size: 7.5, weight: .heavy, design: .monospaced))
                        .foregroundColor(levels.channelCount >= 2 ? .black : .white.opacity(0.8))
                        .padding(.horizontal, 3.5)
                        .padding(.vertical, 1)
                        .background(levels.channelCount >= 2 ? Color.cyan : Color.white.opacity(0.18))
                        .clipShape(RoundedRectangle(cornerRadius: 2))

                    if levels.isClipping {
                        Text("CLIP")
                            .font(.system(size: 8, weight: .heavy, design: .monospaced))
                            .foregroundColor(.white)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.red)
                            .clipShape(RoundedRectangle(cornerRadius: 2))
                    }
                }
                .padding(.leading, 12)

                VStack(spacing: 3) {
                    channelBar(label: "L", rmsDB: levels.leftRMSdB, peakDB: levels.leftPeakdB)
                    channelBar(label: "R", rmsDB: levels.rightRMSdB, peakDB: levels.rightPeakdB)
                }

                // dBFS Scale Labels (-45 -30 -20 -10 -6 -3 0 3)
                HStack(spacing: 0) {
                    Spacer().frame(width: 12)
                    ZStack(alignment: .leading) {
                        ForEach(dbScaleLabels, id: \.0) { item in
                            Text(item.0)
                                .font(.system(size: 7.5, weight: .semibold, design: .monospaced))
                                .foregroundColor(.white.opacity(0.75))
                                .position(x: item.1 * 124 + 4, y: 5)
                        }
                    }
                    .frame(width: 132, height: 10)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
    }

    private func channelBar(label: String, rmsDB: Float, peakDB: Float) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundColor(.white.opacity(0.85))
                .frame(width: 8, alignment: .leading)

            GeometryReader { geo in
                let totalW = geo.size.width
                let rmsFrac = normalizedDB(rmsDB)
                let peakFrac = normalizedDB(peakDB)

                // Zones matching Blackmagic screenshot: Green (-45..-10), Yellow (-10..-3), Red (-3..+3)
                let greenEnd: CGFloat = 0.65
                let yellowEnd: CGFloat = 0.85

                ZStack(alignment: .leading) {
                    // Dimmed background zones (exact Blackmagic dark green / olive / dark red segments)
                    HStack(spacing: 1) {
                        Rectangle()
                            .fill(Color(red: 0.12, green: 0.32, blue: 0.08))
                            .frame(width: totalW * greenEnd)
                        Rectangle()
                            .fill(Color(red: 0.36, green: 0.32, blue: 0.06))
                            .frame(width: totalW * (yellowEnd - greenEnd))
                        Rectangle()
                            .fill(Color(red: 0.38, green: 0.08, blue: 0.06))
                            .frame(maxWidth: .infinity)
                    }

                    // Active RMS fill clipped to current level
                    HStack(spacing: 1) {
                        Rectangle()
                            .fill(Color(red: 0.32, green: 0.92, blue: 0.16))
                            .frame(width: totalW * greenEnd)
                        Rectangle()
                            .fill(Color(red: 0.96, green: 0.82, blue: 0.12))
                            .frame(width: totalW * (yellowEnd - greenEnd))
                        Rectangle()
                            .fill(Color(red: 0.95, green: 0.15, blue: 0.12))
                            .frame(maxWidth: .infinity)
                    }
                    .mask(
                        HStack(spacing: 0) {
                            Rectangle()
                                .frame(width: max(0, totalW * rmsFrac))
                            Spacer(minLength: 0)
                        }
                    )

                    // Thin Peak hold tick
                    if peakFrac > 0.02 {
                        Rectangle()
                            .fill(peakDB >= -1.0 ? Color.red : Color.white)
                            .frame(width: 2)
                            .offset(x: min(totalW - 2, max(0, totalW * peakFrac - 1)))
                    }
                }
            }
            .frame(width: 132, height: 7)
            .clipShape(RoundedRectangle(cornerRadius: 1))
        }
    }

    private func normalizedDB(_ db: Float) -> CGFloat {
        // Map -45 dBFS .. +3 dBFS -> 0.0 .. 1.0
        let clamped = min(max(db, -45.0), 3.0)
        return CGFloat((clamped + 45.0) / 48.0)
    }
}
