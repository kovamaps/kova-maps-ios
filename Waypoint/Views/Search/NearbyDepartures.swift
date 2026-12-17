import CoreLocation
import SwiftUI

struct NearbyDepartures: View {
    let location: CLLocation?
    let mapCenter: CLLocationCoordinate2D?
    @Environment(\.dismiss) private var dismiss
    @State private var bus = false
    @State private var useMap = false
    @State private var stops: [NearbyTransit.Stop]?
    @State private var selection: NearbyTransit.Stop?
    @State private var line = ""

    private var center: CLLocationCoordinate2D? {
        useMap ? mapCenter : location?.coordinate ?? mapCenter
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Service", selection: $bus) {
                        Text("Subway").tag(false)
                        Text("Bus").tag(true)
                    }.pickerStyle(.segmented)
                    if location != nil, mapCenter != nil {
                        Toggle("Use map center", isOn: $useMap)
                    } else if mapCenter != nil {
                        Label("Location unavailable. Showing stops near the map center.", systemImage: "map")
                            .foregroundStyle(.secondary)
                    }
                }
                if center == nil {
                    Text("Allow location access in Settings or move the map to New York City.")
                } else if let stops {
                    if stops.isEmpty {
                        Text("No MTA stops within 1.2 km. Try another part of New York City.")
                    } else if let stop = selection {
                        Section {
                            Picker("Stop", selection: $selection) {
                                ForEach(stops) { item in
                                    Text(verbatim: "\(item.name) · \(item.meters) m · \(item.lines.joined(separator: ", "))")
                                        .tag(Optional(item))
                                }
                            }.pickerStyle(.navigationLink)
                            Picker("Line", selection: $line) {
                                ForEach(stop.lines, id: \.self) { Text(verbatim: $0).tag($0) }
                            }
                        }
                        if stop.lines.contains(line) {
                            DepartureTimes(stop: stop, line: line)
                                .id("\(bus)-\(stop.id)-\(line)")
                        }
                    }
                } else {
                    ProgressView("Finding stops…")
                }
            }
            .navigationTitle("MTA departures")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onChange(of: selection) { _, stop in line = stop?.lines.first ?? "" }
            .task(id: "\(bus)-\(useMap)-\(center == nil)") {
                stops = nil
                selection = nil
                guard let center else { return }
                let found = await NearbyTransit.stops(near: center, bus: bus)
                guard !Task.isCancelled else { return }
                stops = found
                selection = found.first
                line = found.first?.lines.first ?? ""
            }
        }
    }
}

private struct DepartureTimes: View {
    let stop: NearbyTransit.Stop
    let line: String
    @Environment(\.scenePhase) private var phase
    @State private var board: NearbyTransit.Board?

    var body: some View {
        Section {
            if let board {
                TimelineView(.periodic(from: .now, by: 10)) { context in
                    content(board.current(at: context.date))
                }
            } else {
                ProgressView("Checking departures…")
            }
        } header: {
            Label(stop.name, systemImage: stop.bus ? "bus.fill" : "tram.fill")
                .textCase(nil).font(.headline)
        } footer: {
            if board != .unconfigured { Text("MTA estimates refresh every 45 seconds while open.") }
        }
        .task(id: phase) {
            guard phase == .active else { return }
            while !Task.isCancelled {
                let result = await NearbyTransit.load(stop: stop, line: line)
                guard !Task.isCancelled else { return }
                board = result
                if result == .unconfigured { return }
                do { try await Task.sleep(for: .seconds(45)) } catch { return }
            }
        }
    }

    @ViewBuilder private func content(_ state: NearbyTransit.Board) -> some View {
        switch state {
        case .stale: Text("MTA data is out of date. Waiting for new predictions.")
        case .unavailable: Text("MTA predictions unavailable. Trying again soon.")
        case .unconfigured: Text("Bus Time is not configured. Subway departures are still available.")
        case let .received(timestamp, predictions):
            VStack(alignment: .leading, spacing: 14) {
                if predictions.isEmpty { Text("No upcoming departures reported.") }
                ForEach(Array(predictions.prefix(6).enumerated()), id: \.offset) { _, prediction in
                    HStack(alignment: .firstTextBaseline) {
                        Text(verbatim: prediction.line).bold().foregroundStyle(.tint)
                        VStack(alignment: .leading) {
                            switch prediction.destination {
                            case .toward(let name):
                                Text("Toward").font(.caption).foregroundStyle(.secondary)
                                Text(verbatim: name)
                            case .nextStop(let name):
                                Text("Next stop").font(.caption).foregroundStyle(.secondary)
                                Text(verbatim: name)
                            case nil:
                                EmptyView()
                            }
                        }
                        Spacer()
                        Text(prediction.time, style: .relative).font(.headline.monospacedDigit())
                    }
                    .accessibilityElement(children: .combine)
                }
                HStack {
                    Text("Updated")
                    Text(timestamp, style: .time)
                }.font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
