import SwiftUI

/// A quiet, textual comparison that fits the Mapbox edition's glass route cards.
struct MapboxTransitEffortView: View {
    let route: RouteOption
    var comparison: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let summary = MapboxTransitEffort.summary(for: route) {
                Text(summary)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.primary)
            }
            if let comparison {
                Text(comparison)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("transitEffortSummary")
    }
}
