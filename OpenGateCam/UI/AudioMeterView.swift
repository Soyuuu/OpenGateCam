import SwiftUI

// MARK: - Compact Bottom-Right Stereo Audio VU Meter (Short Mic Name + Slim L/R Bars, No Scale Numbers)

struct AudioMeterView: View {
    let micName: String
    let levels: AudioMeterLevels
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(micName)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(.white.opacity(0.88))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 74, alignment: .leading)

                    Text(levels.channelCount >= 2 ? "ST" : "1CH")
                        .font(.system(size: 7, weight: .heavy, design: .monospaced))
                        .foregroundColor(levels.channelCount >= 2 ? .black : .white.opacity(0.8))
                        .padding(.horizontal, 3)
                        .padding(.vertical, 0.5)
                        .background(levels.channelCount >= 2 ? Color.cyan : Color.white.opacity(0.18))
                        .clipShape(RoundedRectangle(cornerRadius: 2))

                    if levels.isClipping {
                        Text("CLIP")
                            .font(.system(size: 7, weight: .heavy, design: .monospaced))
                            .foregroundColor(.white)
                            .padding(.horizontal, 3)
                            .padding(.vertical, 0.5)
                            .background(Color.red)
                            .clipShape(RoundedRectangle(cornerRadius: 2))
                    }
                }
                .padding(.leading, 10)

                VStack(spacing: 2.5) {
                    channelBar(label: "L", rmsDB: levels.leftRMSdB, peakDB: levels.leftPeakdB)
                    channelBar(label: "R", rmsDB: levels.rightRMSdB, peakDB: levels.rightPeakdB)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(Color.black.opacity(0.45))
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func channelBar(label: String, rmsDB: Float, peakDB: Float) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.system(size: 8, weight: .bold, design: .monospaced))
                .foregroundColor(.white.opacity(0.82))
                .frame(width: 7, alignment: .leading)

            GeometryReader { geo in
                let totalW = geo.size.width
                let rmsFrac = normalizedDB(rmsDB)
                let peakFrac = normalizedDB(peakDB)

                let greenEnd: CGFloat = 0.65
                let yellowEnd: CGFloat = 0.85

                ZStack(alignment: .leading) {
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

                    if peakFrac > 0.03 {
                        Rectangle()
                            .fill(Color.white.opacity(0.95))
                            .frame(width: 1.5, height: 5)
                            .offset(x: min(max(0, totalW * peakFrac - 1), totalW - 1.5))
                    }
                }
            }
            .frame(width: 96, height: 5)
            .clipShape(RoundedRectangle(cornerRadius: 1.5))
        }
    }

    private func normalizedDB(_ db: Float) -> CGFloat {
        let clamped = min(max(db, -45.0), 3.0)
        return CGFloat((clamped + 45.0) / 48.0)
    }
}
