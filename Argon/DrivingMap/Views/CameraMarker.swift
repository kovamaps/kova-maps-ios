import SwiftUI

public struct CameraMarker: View {
    public let camera: SpeedCamera
    public let alertLevel: AlertLevel

    public init(camera: SpeedCamera, alertLevel: AlertLevel) {
        self.camera = camera
        self.alertLevel = alertLevel
    }

    public var body: some View {
        VStack(spacing: 2) {
            ZStack {
                Circle()
                    .fill(badgeBackground)
                    .frame(width: 34, height: 34)
                    .shadow(color: .black.opacity(0.35), radius: 4, y: 2)

                Circle()
                    .strokeBorder(.white, lineWidth: 2)
                    .frame(width: 34, height: 34)

                Image(systemName: camera.type.systemImage)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
            }
            .scaleEffect(alertLevel == .insideZone ? 1.22 : (alertLevel == .approaching ? 1.1 : 1.0))
            .animation(.spring(duration: 0.3), value: alertLevel)

            // Direction indicator wedge
            Image(systemName: "arrowtriangle.up.fill")
                .font(.system(size: 8))
                .foregroundStyle(badgeBackground)
                .rotationEffect(.degrees(camera.headingDegrees))
        }
    }

    private var badgeBackground: Color {
        switch alertLevel {
        case .insideZone:
            return .red
        case .approaching:
            return .orange
        case .none:
            switch camera.type {
            case .speedTrap: return .purple
            case .redLight: return .pink
            case .averageSpeed: return .indigo
            case .fixedRadar: return .blue
            }
        }
    }
}
