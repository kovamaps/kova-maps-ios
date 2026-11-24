import SwiftUI

/// The camera warning under the turn banner while driving: what kind of camera, how far until
/// its coverage, and red once the car is inside it (or over its limit). Apple-plain on purpose:
/// one line, no cone drawings, nothing to tap. Tolls get their own wording.
struct SpeedCameraAlertBar: View {
    let alert: SpeedCameraAlert
    var usesMiles = true

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: alert.camera.type.symbol)
                .font(.headline.weight(.bold))
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail).font(.caption).opacity(0.85)
            }
            Spacer(minLength: 0)
            if let limit = limitText {
                Text(limit)
                    .font(.caption.weight(.bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.white.opacity(0.2), in: Capsule())
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(alert.level.tint.gradient, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title), \(detail)")
    }

    private var title: String {
        if alert.camera.type.isToll {
            return alert.level == .approaching ? "\(alert.camera.type.title) ahead" : "Passing \(alert.camera.type.title.lowercased())"
        }
        return switch alert.level {
        case .approaching: "\(alert.camera.type.title) ahead"
        case .inZone: alert.isOverLimit ? "Over the limit in a camera zone" : "In \(alert.camera.type.title.lowercased()) zone"
        }
    }

    private var detail: String {
        // A toll bills the plate or tag whatever the speed: "hold your speed" means nothing there.
        if alert.camera.type.isToll, alert.level == .inZone { return alert.camera.name ?? "Billed by tag or plate" }
        if alert.level == .inZone { return "Hold your speed" }
        let metres = alert.distanceMeters
        if usesMiles {
            let feet = metres * 3.28084
            return feet < 1_000 ? "\(Int((feet / 50).rounded() * 50)) ft" : String(format: "%.1f mi", metres / 1_609.344)
        }
        return metres < 1_000 ? "\(Int((metres / 10).rounded() * 10)) m" : String(format: "%.1f km", metres / 1_000)
    }

    private var limitText: String? {
        guard let kph = alert.camera.maxSpeedKph else { return nil }
        return usesMiles ? "\(Int((Double(kph) * 0.621371).rounded())) mph" : "\(kph) km/h"
    }
}
