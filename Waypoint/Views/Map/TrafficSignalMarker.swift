import SwiftUI

/// A small traffic light or stop sign standing on the map at its junction.
struct TrafficSignalMarker: View {
    let kind: TrafficSignal.Kind

    var body: some View {
        switch kind {
        case .light:
            VStack(spacing: 1.5) {
                Circle().fill(Color(red: 0.95, green: 0.22, blue: 0.2))
                Circle().fill(Color(red: 1, green: 0.8, blue: 0.1))
                Circle().fill(Color(red: 0.2, green: 0.8, blue: 0.35))
            }
            .frame(width: 7, height: 24)
            .padding(.horizontal, 3.5)
            .padding(.vertical, 3)
            .background(Color(white: 0.1), in: Capsule())
            .overlay { Capsule().stroke(.white, lineWidth: 1.5) }
            .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
            .accessibilityLabel("Traffic light")
        case .stop:
            Image(systemName: "octagon.fill")
                .font(.system(size: 17))
                .foregroundStyle(Color(red: 0.85, green: 0.12, blue: 0.12))
                .overlay { Image(systemName: "octagon").font(.system(size: 17, weight: .bold)).foregroundStyle(.white) }
                .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                .accessibilityLabel("Stop sign")
        }
    }
}
