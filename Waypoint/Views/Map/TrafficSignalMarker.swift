import SwiftUI

/// A small traffic light or stop sign standing on the map at its junction.
struct TrafficSignalMarker: View {
    let kind: TrafficSignal.Kind
    var isAllWay = false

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
            // Drawn like Apple Maps' stop sign: a white-edged red octagon with STOP on it, and the
            // ALL WAY plate underneath at an all-way stop. The bare red shape read as a red dot.
            VStack(spacing: 1.5) {
                ZStack {
                    Image(systemName: "octagon.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(Color(red: 0.8, green: 0.1, blue: 0.12))
                    Image(systemName: "octagon")
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(.white)
                    Text("STOP")
                        .font(.system(size: 7, weight: .black))
                        .tracking(-0.2)
                        .foregroundStyle(.white)
                }
                if isAllWay {
                    Text("ALL WAY")
                        .font(.system(size: 5.5, weight: .heavy))
                        .foregroundStyle(Color(red: 0.8, green: 0.1, blue: 0.12))
                        .padding(.horizontal, 2.5)
                        .padding(.vertical, 1)
                        .background(.white, in: RoundedRectangle(cornerRadius: 1.5))
                        .overlay { RoundedRectangle(cornerRadius: 1.5).stroke(Color(red: 0.8, green: 0.1, blue: 0.12), lineWidth: 0.6) }
                }
            }
            .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(isAllWay ? "All-way stop" : "Stop sign")
        }
    }
}
