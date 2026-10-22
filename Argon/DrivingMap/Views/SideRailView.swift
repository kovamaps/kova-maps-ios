import SwiftUI

public struct SideRailView: View {
    public let trackingMode: TrackingMode
    public let is3DPitchEnabled: Bool
    public let isSimulating: Bool
    public let onOpenLayers: () -> Void
    public let onCycleTracking: () -> Void
    public let onTogglePitch: () -> Void
    public let onOpenQuickSearch: () -> Void
    public let onToggleSimulation: () -> Void

    public var body: some View {
        VStack(spacing: 12) {
            railButton(
                icon: "square.3.layers.3d",
                subtitle: "Layers",
                isActive: false,
                action: onOpenLayers
            )

            railButton(
                icon: trackingMode.systemImage,
                subtitle: trackingMode.label,
                isActive: trackingMode != .freeRoam,
                action: onCycleTracking
            )

            railButton(
                icon: is3DPitchEnabled ? "view.3d" : "view.2d",
                subtitle: is3DPitchEnabled ? "3D" : "2D",
                isActive: is3DPitchEnabled,
                action: onTogglePitch
            )

            railButton(
                icon: "magnifyingglass",
                subtitle: "Search",
                isActive: false,
                action: onOpenQuickSearch
            )

            Divider()
                .frame(width: 32)

            railButton(
                icon: isSimulating ? "pause.circle.fill" : "play.circle.fill",
                subtitle: isSimulating ? "Sim On" : "Demo",
                isActive: isSimulating,
                action: onToggleSimulation
            )
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(.white.opacity(0.22), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.25), radius: 12, y: 6)
    }

    private func railButton(
        icon: String,
        subtitle: String,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(isActive ? Color.accentColor : Color.primary)
            .frame(width: 46, height: 46)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isActive ? Color.accentColor.opacity(0.16) : Color.clear)
            )
        }
        .buttonStyle(.plain)
    }
}
