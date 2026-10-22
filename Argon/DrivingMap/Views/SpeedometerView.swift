import SwiftUI

public struct SpeedometerView: View {
    public let speedMps: Double
    public let speedLimitKph: Int?
    public let useMph: Bool

    public var displayedSpeed: Int {
        let factor = useMph ? 2.23694 : 3.6
        return max(0, Int((speedMps * factor).rounded()))
    }

    public var displayedLimit: Int? {
        guard let speedLimitKph else { return nil }
        if useMph {
            return Int((Double(speedLimitKph) * 0.621371).rounded())
        }
        return speedLimitKph
    }

    public var body: some View {
        HStack(spacing: 12) {
            VStack(spacing: 0) {
                Text("\(displayedSpeed)")
                    .font(.system(size: 32, weight: .black, design: .rounded))
                    .contentTransition(.numericText())
                Text(useMph ? "MPH" : "KM/H")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .frame(width: 72, height: 72)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(.white.opacity(0.25), lineWidth: 1)
            )

            if let limit = displayedLimit {
                VStack(spacing: 1) {
                    Text("LIMIT")
                        .font(.system(size: 8, weight: .heavy))
                        .foregroundStyle(.black)
                    Text("\(limit)")
                        .font(.system(size: 20, weight: .black, design: .rounded))
                        .foregroundStyle(.black)
                }
                .frame(width: 52, height: 64)
                .background(.white, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(.red, lineWidth: 4)
                )
            }
        }
        .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
    }
}
