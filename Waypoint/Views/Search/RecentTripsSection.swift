import SwiftUI

struct RecentTripsSection: View {
    var history = TripHistory.shared
    let repeatTrip: (RecentTrip) -> Void
    @State private var expanded = false

    var body: some View {
        if !history.trips.isEmpty {
            Section("Recent Trips") {
                ForEach(history.trips.prefix(expanded ? 10 : 3)) { trip in
                    Button {
                        guard history.trips.contains(where: { $0.id == trip.id }) else { return }
                        repeatTrip(trip)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: trip.mode?.symbolName ?? "arrow.triangle.turn.up.right.diamond")
                                .frame(width: 28).accessibilityHidden(true)
                            VStack(alignment: .leading) {
                                Text(trip.name).foregroundStyle(.primary)
                                HStack(spacing: 4) {
                                    Text(LocalizedStringKey(trip.mode?.label ?? ""))
                                    if trip.stops.count == 1 {
                                        Text("· 1 stop")
                                    } else if !trip.stops.isEmpty {
                                        Text("· \(trip.stops.count) stops")
                                    }
                                }
                                .font(.subheadline).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "arrow.clockwise").accessibilityHidden(true)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Get new directions from your location")
                    .accessibilityAction(named: "Delete") { history.remove(trip.id) }
                    .swipeActions {
                        Button("Delete", role: .destructive) { history.remove(trip.id) }
                    }
                }
                if history.trips.count > 3 {
                    Button(expanded ? "Show Less" : "Show All Trips") { expanded.toggle() }
                }
            }
        }
    }
}
