import SwiftUI

/// A quicker route found mid-drive.
struct FasterRouteOffer: Identifiable {
    let id = UUID()
    let route: RouteOption
    let savedSeconds: TimeInterval
    /// The trip and the state of its stops it was worked out for; taken only while both hold.
    var trip = 0
    var stopsRevision = 0

    var savedMinutes: Int { max(2, Int((savedSeconds / 60).rounded())) }
}

/// Apple's "Faster route available" card: what it saves and which way, with a clear way to take
/// it or stay put. It sits just above the arrival card and dismisses itself if ignored.
struct FasterRouteCard: View {
    let offer: FasterRouteOffer
    let onAccept: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(Color.green, in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text("Faster Route Available")
                    .font(.headline)
                Text(offer.route.summary.isEmpty
                     ? "Saves \(offer.savedMinutes) min"
                     : "Saves \(offer.savedMinutes) min via \(offer.route.summary)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                    .padding(-4)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Keep current route")
            Button("Go", action: onAccept)
                .font(.headline)
                .foregroundStyle(.white)
                .padding(.horizontal, 18)
                .frame(height: 40)
                .background(Color.green, in: Capsule())
                .buttonStyle(.plain)
                .accessibilityLabel("Take faster route, saves \(offer.savedMinutes) minutes")
                .accessibilityIdentifier("acceptFasterRoute")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}
