import SwiftUI

struct MapboxConnectionLabView: View {
    let routes: [RouteOption]
    let selectedRouteID: RouteOption.ID?
    var fetch: @Sendable (URL) async -> Data? = MTARealtimeService.fetch
    @State private var predictions = ConnectionPredictions()
    @State private var checking = true
    @Environment(\.scenePhase) private var phase
    @Environment(\.dismiss) private var dismiss
    @State private var delayMinutes = 0.0

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label("Will I make the transfer?", systemImage: "arrow.triangle.branch")
                        .font(.title3.bold())
                    Text("For NYC subway rides, we look for one train within 2 minutes of each planned boarding. Matches are estimates. Allow extra time for stairs or elevators.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Text("What-if delay: \(Int(delayMinutes)) min")
                        .font(.headline.monospacedDigit())
                    Slider(value: $delayMinutes, in: 0...15, step: 1)
                        .tint(.teal)
                        .accessibilityLabel("Hypothetical inbound delay")
                        .accessibilityValue("\(Int(delayMinutes)) minutes")
                        .accessibilityIdentifier("connectionLabDelay")
                    Text("Simulation only. Each inbound delay is independent. The next ride stays on schedule.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(routes.enumerated()), id: \.element.id) { index, route in
                    Section("Option \(index + 1) · \(route.shortDuration)\(route.id == selectedRouteID ? " · Selected" : "")") {
                        let connections = MapboxConnectionLab.connections(for: route)
                        if connections.isEmpty {
                            Label("No transfers to stress-test", systemImage: "arrow.right")
                            Text("A direct ride avoids connection risk, but can still be delayed.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(connections) { connection in
                            connectionRow(connection, route: route)
                        }
                    }
                }
                Section {
                    Text("Live times refresh every 45 seconds for the selected option. If the inbound train can’t be identified after boarding, the estimate assumes a scheduled arrival.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .task(id: phase == .active ? selectedRouteID : nil) {
                guard phase == .active, let route = routes.first(where: { $0.id == selectedRouteID }) else { return }
                checking = true
                while !Task.isCancelled {
                    let results = await ConnectionPredictions.load(route, previous: predictions, fetch: fetch)
                    guard !Task.isCancelled else { return }
                    predictions = results
                    checking = false
                    do { try await Task.sleep(for: .seconds(45)) } catch { return }
                }
            }
            .navigationTitle("Connection Lab")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    private func connectionRow(_ connection: MapboxConnectionLab.Connection, route: RouteOption) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(connection.arrivingLine) → \(connection.departingLine)")
                .font(.headline)
            Text(connection.arrivalStop == connection.departureStop
                 ? connection.departureStop
                 : "\(connection.arrivalStop) → \(connection.departureStop)")
                .font(.subheadline)
            if route.id == selectedRouteID {
                TimelineView(.periodic(from: .now, by: 5)) { context in
                    VStack(alignment: .leading, spacing: 6) {
                        liveRow(connection, route: route, now: context.date)
                    }
                }
                Divider()
            }
            Text("Schedule simulation").font(.caption.bold()).foregroundStyle(.secondary)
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

    @ViewBuilder
    private func liveRow(_ connection: MapboxConnectionLab.Connection, route: RouteOption, now: Date) -> some View {
        let step = route.transitSteps[connection.id - 1]
        let next = predictions[route.transitSteps[connection.id].id]
        if let inbound = predictions[step.id], let outbound = next,
           let margin = connection.liveMargin(inbound: inbound, outbound: outbound, now: now),
           let arrival = inbound.arrival, let walk = connection.walkingSeconds {
            let verdict = margin < 0 ? "Likely miss" : margin < 120 ? "Tight transfer" : "Likely to make it"
            Label("Live · \(verdict)", systemImage: margin < 120 ? "exclamationmark.triangle" : "checkmark.circle")
                .font(.headline)
            Text("\(MapboxConnectionLab.duration(margin)) \(margin < 0 ? "short" : "to spare")")
                .font(.title3.bold().monospacedDigit())
            Text("Arrive \(arrival, style: .time) · Depart \(outbound.board, style: .time)")
            Text("\(MapboxConnectionLab.duration(walk)) walk + 2 min platform buffer")
            Text("MTA · oldest update \(min(inbound.asOf, outbound.asOf), style: .relative) ago")
                .font(.caption).foregroundStyle(.secondary)
        } else if step.usesMTAData, (step.vehicle.uppercased().contains("SUBWAY") || step.vehicle.uppercased().contains("METRO")), let outbound = next,
                  let margin = connection.onScheduleMargin(outbound: outbound, now: now),
                  let arrival = connection.scheduledArrival {
            let verdict = margin < 0 ? "Not enough time" : margin < 120 ? "Tight transfer" : "Time to transfer"
            Label("If on schedule · \(verdict)", systemImage: "clock")
                .font(.headline)
            Text("\(MapboxConnectionLab.duration(margin)) \(margin < 0 ? "short" : "to spare")")
                .font(.title3.bold().monospacedDigit())
            Text("Scheduled arrival \(arrival, style: .time) · Live departure \(outbound.board, style: .time)")
            Text("Inbound train unconfirmed · MTA departure updated \(outbound.asOf, style: .relative) ago")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            Label(checking ? "Checking live times…" : "Live estimate unavailable",
                  systemImage: checking ? "clock" : "questionmark.circle")
                .foregroundStyle(.secondary)
        }
    }
}
