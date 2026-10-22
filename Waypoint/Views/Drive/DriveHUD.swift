import CoreLocation
import SwiftUI

enum DriveTab: String, CaseIterable, Identifiable {
    case drive, cameras, settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .drive: "Drive"
        case .cameras: "Cameras"
        case .settings: "Alerts"
        }
    }

    var symbol: String {
        switch self {
        case .drive: "steeringwheel"
        case .cameras: "camera.fill"
        case .settings: "bell.badge.fill"
        }
    }
}

/// The bar along the bottom: the tabs, and the way out.
///
/// Drive is the bare map. The other tabs raise a panel above the bar instead of pushing a new
/// screen, so the map — and any alert on it — never leaves view while the driver is in them.
struct DriveTabBar: View {
    @Binding var selection: DriveTab
    let cameraCount: Int
    let onEnd: () -> Void

    var body: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 0) {
                    ForEach(DriveTab.allCases) { tab in
                        tabButton(tab)
                    }
                }
                .padding(4)
                .glassEffect(.regular.interactive(), in: Capsule())

                Button {
                    Haptics.commit()
                    onEnd()
                } label: {
                    Text("End")
                        .font(.headline)
                        .foregroundStyle(.white)
                        .frame(width: 72, height: 58)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.tint(.red).interactive(), in: Capsule())
                .accessibilityIdentifier("driveEndButton")
                .accessibilityLabel("End drive")
            }
        }
    }

    private func tabButton(_ tab: DriveTab) -> some View {
        let isSelected = tab == selection
        return Button {
            Haptics.select()
            // Tapping the open tab again closes its panel, back to the plain map.
            selection = isSelected && tab != .drive ? .drive : tab
        } label: {
            VStack(spacing: 3) {
                Image(systemName: tab.symbol)
                    .font(.system(size: 17, weight: .semibold))
                    .overlay(alignment: .topTrailing) {
                        if tab == .cameras, cameraCount > 0 {
                            Text(cameraCount > 99 ? "99+" : "\(cameraCount)")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 4)
                                .frame(minWidth: 16, minHeight: 16)
                                .background(Color.accentColor, in: Capsule())
                                .offset(x: 12, y: -8)
                        }
                    }
                Text(tab.title)
                    .font(.caption2.weight(.semibold))
            }
            .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background {
                if isSelected {
                    Capsule().fill(Color.accentColor.opacity(0.15))
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("driveTab-\(tab.rawValue)")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}

/// Live speed next to the posted limit, the pair every nav app puts in the bottom corner.
struct DriveSpeedCluster: View {
    let speed: Int?
    let unit: String
    let limit: (value: Int, unit: String)?
    let isOverLimit: Bool

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            if let limit {
                SpeedLimitSign(speedLimit: limit.value, unitLabel: limit.unit)
            }
            // A dash, not a zero, when there's no valid speed — zero would claim the car is parked.
            if let speed {
                CurrentSpeedReadout(speed: speed, unit: unit, isOverLimit: isOverLimit)
            } else {
                CurrentSpeedPlaceholder(unit: unit)
            }
        }
    }
}

private struct CurrentSpeedPlaceholder: View {
    let unit: String

    var body: some View {
        VStack(spacing: 0) {
            Text("–")
                .scaledFont(size: 22, weight: .heavy, relativeTo: .title2)
            Text(unit)
                .scaledFont(size: 9, weight: .semibold, relativeTo: .caption2)
        }
        .foregroundStyle(.secondary)
        .frame(width: 54, height: 54)
        .background(Color(.systemBackground), in: Circle())
        .overlay(Circle().stroke(Color.secondary.opacity(0.3), lineWidth: 2))
        .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
        .accessibilityLabel("Speed unavailable")
    }
}

/// The alert across the top when the car is heading into, or sitting in, a camera's coverage.
struct CameraAlertBanner: View {
    let alert: SpeedCameraAlert
    let distanceText: String
    let usesMiles: Bool

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: alert.camera.type.symbol)
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 48, height: 48)
                .background(alert.camera.type.tint.gradient, in: Circle())
                .overlay(Circle().stroke(.white, lineWidth: 2))

            VStack(alignment: .leading, spacing: 2) {
                Text(headline)
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                Text(detail)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.9))
            }

            Spacer(minLength: 0)

            if let limit = alert.camera.formattedLimit(usesMiles: usesMiles) {
                Text(limit)
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(.black)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.white, in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(14)
        .background(alert.level.tint.gradient, in: RoundedRectangle(cornerRadius: 24))
        .shadow(color: .black.opacity(0.3), radius: 10, y: 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("cameraAlertBanner")
    }

    private var headline: String {
        switch alert.level {
        case .approaching: "\(alert.camera.type.title) ahead"
        case .inZone: "In \(alert.camera.type.title.lowercased()) zone"
        }
    }

    private var detail: String {
        if alert.isOverLimit { return "Slow down — over the camera's limit" }
        switch alert.level {
        case .approaching: return "In \(distanceText)"
        case .inZone:
            return alert.camera.reportedAt == nil ? "Camera is watching this stretch" : "Reported by you"
        }
    }
}

/// The honest state when there's no location to drive with.
struct LocationDeniedBanner: View {
    @Environment(\.openURL) private var openURL

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "location.slash.fill")
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text("Location is off")
                    .font(.headline)
                Text("Camera alerts need your location while driving.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button("Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(14)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22))
    }
}

// MARK: Panels

/// Cameras near the car, nearest first, plus the speed-trap report button.
struct NearbyCamerasPanel: View {
    let session: DriveSession
    let onSelect: (SpeedCamera) -> Void

    private var origin: CLLocationCoordinate2D? { session.location.currentLocation?.coordinate }

    private var sorted: [(camera: SpeedCamera, distance: Double?)] {
        session.visibleCameras
            .map { camera in (camera, origin.map { RadarGeometry.distance(from: $0, to: camera.coordinate) }) }
            .sorted { ($0.distance ?? .infinity) < ($1.distance ?? .infinity) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Nearby Cameras")
                    .font(.headline)
                Spacer()
                Button {
                    session.reportSpeedTrap()
                } label: {
                    Label("Report Trap", systemImage: "light.beacon.max.fill")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(SpeedCamera.CameraType.speedTrap.tint)
                .disabled(session.location.currentLocation == nil)
                .accessibilityIdentifier("reportSpeedTrapButton")
            }

            if sorted.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(sorted.prefix(40), id: \.camera.id) { entry in
                            row(entry.camera, distance: entry.distance)
                        }
                    }
                }
                .frame(maxHeight: 240)
            }

            // ODbL requires the credit wherever the data is shown.
            Text("Camera locations © OpenStreetMap contributors. Coverage cones show typical reach, not measured.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        switch session.cameras.status {
        case .loading:
            HStack(spacing: 8) {
                ProgressView()
                Text("Looking for cameras nearby…")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 60)
        case .failed:
            Text("Couldn't load camera data. It'll try again as you move.")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 60)
        case .idle, .loaded:
            Text("No cameras mapped around here.")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 60)
        }
    }

    private func row(_ camera: SpeedCamera, distance: Double?) -> some View {
        Button {
            onSelect(camera)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: camera.type.symbol)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(camera.type.tint.gradient, in: Circle())

                VStack(alignment: .leading, spacing: 1) {
                    Text(camera.type.title)
                        .font(.subheadline.weight(.semibold))
                    Text(subtitle(for: camera))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if let distance {
                    Text(session.formattedDistance(distance))
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(10)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 14))
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .contextMenu {
            if camera.reportedAt != nil {
                Button("Remove Report", systemImage: "trash", role: .destructive) {
                    session.cameras.removeReport(id: camera.id)
                }
            }
        }
    }

    private func subtitle(for camera: SpeedCamera) -> String {
        var parts: [String] = []
        if let limit = camera.formattedLimit(usesMiles: session.usesMiles) { parts.append(limit) }
        parts.append(camera.isOmnidirectional ? "Direction unknown" : "Faces \(compassPoint(camera.headingDegrees))")
        if let reportedAt = camera.reportedAt {
            parts.append("Reported \(reportedAt.formatted(.relative(presentation: .named)))")
        }
        return parts.joined(separator: " · ")
    }

    private func compassPoint(_ degrees: Double) -> String {
        let points = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
        let index = Int((RadarGeometry.normalizedBearing(degrees) / 45).rounded()) % points.count
        return points[index]
    }
}

struct DriveSettingsPanel: View {
    @Bindable var settings: DriveSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Camera Alerts")
                .font(.headline)

            Toggle("Show coverage cones", isOn: $settings.showsCoverageCones)
            Toggle("Vibrate on alerts", isOn: $settings.alertHapticsEnabled)

            Divider()

            ForEach(SpeedCamera.CameraType.allCases) { type in
                Toggle(isOn: settings.isEnabled(type)) {
                    Label {
                        Text(type.title)
                    } icon: {
                        Image(systemName: type.symbol)
                            .foregroundStyle(type.tint)
                    }
                }
                .accessibilityIdentifier("driveCameraType-\(type.rawValue)")
            }
        }
        .font(.subheadline)
    }
}
