import SwiftUI

/// Completed trips (`TripHistory`) on the search sheet's list. Swipe or the VoiceOver action
/// deletes one.
struct RecentTripsSection: View {
    var history = TripHistory.shared
    let repeatTrip: (RecentTrip) -> Void
    @State private var expanded = false

    var body: some View {
        if !history.trips.isEmpty {
            Section("Recent Trips") {
                ForEach(history.trips.prefix(expanded ? TripHistory.limit : 3)) { trip in
                    RecentTripButton(trip: trip, history: history, repeatTrip: repeatTrip)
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

/// The same trips on Kova's full-screen search page (`WaypointSearchScreen`), a scroll view with
/// no swipe actions: touch and hold (or the VoiceOver action) deletes one.
struct RecentTripsCard: View {
    var history = TripHistory.shared
    let repeatTrip: (RecentTrip) -> Void
    @State private var expanded = false

    var body: some View {
        if !history.trips.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("RECENT TRIPS").font(.caption.weight(.bold)).foregroundStyle(.secondary)
                    .accessibilityLabel("Recent Trips").accessibilityAddTraits(.isHeader)
                ForEach(history.trips.prefix(expanded ? TripHistory.limit : 3)) { trip in
                    RecentTripButton(trip: trip, history: history, repeatTrip: repeatTrip)
                        .contextMenu {
                            Button("Delete", systemImage: "trash", role: .destructive) { history.remove(trip.id) }
                        }
                }
                if history.trips.count > 3 {
                    Button(expanded ? "Show Less" : "Show All Trips") { expanded.toggle() }
                        .font(.subheadline.weight(.semibold))
                        .frame(minHeight: 44)
                }
            }
            .padding(14)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
        }
    }
}

private struct RecentTripButton: View {
    let trip: RecentTrip
    let history: TripHistory
    let repeatTrip: (RecentTrip) -> Void

    var body: some View {
        Button {
            // Deleted (or cleared by an account change) while the row was still on screen.
            guard history.trips.contains(where: { $0.id == trip.id }) else { return }
            repeatTrip(trip)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: trip.mode?.symbolName ?? "arrow.triangle.turn.up.right.diamond")
                    .foregroundStyle(.teal)
                    .frame(width: 28).accessibilityHidden(true)
                VStack(alignment: .leading) {
                    Text(trip.name).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                    HStack(spacing: 4) {
                        Text(LocalizedStringKey(trip.mode?.label ?? ""))
                        if trip.stops.count == 1 {
                            Text("· 1 stop")
                        } else if !trip.stops.isEmpty {
                            Text("· \(trip.stops.count) stops")
                        }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "arrow.clockwise").font(.caption).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Read as "Museum, Walk, 2 stops", not with the subtitle's separator dot.
        .accessibilityLabel(trip.accessibilityLabel)
        .accessibilityHint("Get new directions from your location")
        .accessibilityAction(named: "Delete") { history.remove(trip.id) }
    }
}
