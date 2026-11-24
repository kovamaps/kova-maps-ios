import SwiftUI

/// Uses only the route response already in memory; no location collection or extra requests.
struct MapboxConnectionLabView: View {
    let routes: [RouteOption]
    @Environment(\.dismiss) private var dismiss
    @State private var delayMinutes = 0.0

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label("Rehearse the unexpected", systemImage: "arrow.triangle.branch")
                        .font(.title3.bold())
                        .foregroundStyle(.teal)
                    Text("What if a ride arrives late? Explore the time left to board your next ride after its scheduled transfer walk.")
                    Text("Inbound delay: \(Int(delayMinutes)) min")
                        .font(.headline.monospacedDigit())
                    Slider(value: $delayMinutes, in: 0...15, step: 1)
                        .tint(.teal)
                        .accessibilityLabel("Hypothetical inbound delay")
                        .accessibilityValue("\(Int(delayMinutes)) minutes")
                        .accessibilityIdentifier("connectionLabDelay")
                    Text("Schedule simulation • not live predictions. Each transfer is tested independently; delays do not accumulate. The next ride is assumed on time. Platform access and boarding cutoffs may need extra time.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(routes.enumerated()), id: \.element.id) { index, route in
                    Section("Option \(index + 1) · \(route.shortDuration)") {
                        let connections = MapboxConnectionLab.connections(for: route)
                        if connections.isEmpty {
                            Label("No transfers to stress-test", systemImage: "arrow.right")
                            Text("A direct ride avoids connection risk, but can still be delayed.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(connections) { connection in
                            connectionRow(connection)
                        }
                    }
                }
                Section {
                    Text("Works with the itinerary already loaded, even if connectivity drops. Times remain those of that itinerary. Refresh directions for a new schedule; this tool cannot predict the next service if a connection is missed.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Connection Lab")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    private func connectionRow(_ connection: MapboxConnectionLab.Connection) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(connection.arrivingLine) → \(connection.departingLine)")
                .font(.headline)
            Text(connection.arrivalStop == connection.departureStop
                 ? connection.departureStop
                 : "\(connection.arrivalStop) → \(connection.departureStop)")
                .font(.subheadline)
            if let cushion = connection.cushion(delayMinutes: delayMinutes) {
                Label(cushion > 0 ? "\(MapboxConnectionLab.duration(cushion)) left after walking"
                      : cushion == 0 ? "No time left for boarding"
                      : "\(MapboxConnectionLab.duration(cushion)) short of connection",
                      systemImage: cushion > 0 ? "hourglass" : "exclamationmark.triangle")
                    .font(.subheadline.bold())
                    .foregroundStyle(cushion > 0 ? Color.teal : Color.orange)
                if let gap = connection.scheduledGap, let walk = connection.walkingSeconds {
                    Text("\(MapboxConnectionLab.duration(gap)) scheduled gap − \(MapboxConnectionLab.duration(walk)) walk − \(Int(delayMinutes))m delay")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Label("Connection cushion unavailable", systemImage: "questionmark.circle")
                Text("Missing or inconsistent transfer times or walking steps. No estimate is assumed.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}
