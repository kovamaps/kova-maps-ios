import SwiftUI

public struct AlertBanner: View {
    public let alertState: CameraAlertState

    public var body: some View {
        if alertState.level != .none, let camera = alertState.camera {
            HStack(spacing: 14) {
                Image(systemName: camera.type.systemImage)
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 46, height: 46)
                    .background(.white.opacity(0.22), in: Circle())

                VStack(alignment: .leading, spacing: 2) {
                    Text(alertState.level == .insideZone ? "INSIDE ENFORCEMENT ZONE" : "APPROACHING CAMERA")
                        .font(.caption.weight(.heavy))
                        .foregroundStyle(.white.opacity(0.9))

                    Text(camera.type.displayName)
                        .font(.headline.weight(.bold))
                        .foregroundStyle(.white)
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 2) {
                    Text("\(Int(alertState.distanceMeters.rounded())) m")
                        .font(.system(size: 22, weight: .black, design: .rounded))
                        .foregroundStyle(.white)
                        .contentTransition(.numericText())

                    if let limit = camera.maxspeedKph {
                        Text("Limit \(limit) km/h")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.9))
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(alertState.level == .insideZone ? Color.red.gradient : Color.orange.gradient)
            )
            .shadow(color: (alertState.level == .insideZone ? Color.red : Color.orange).opacity(0.45), radius: 14, y: 6)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}
