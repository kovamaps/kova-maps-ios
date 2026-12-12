import MapKit
import SwiftUI

struct CitiBikeSection: View {
    let center: CLLocationCoordinate2D
    var service = CitiBikeService.shared
    let onSelect: (MKMapItem) -> Void
    @State private var expanded = false
    @State private var result: CitiBikeService.Result?
    @State private var refresh = 0
    @Environment(\.scenePhase) private var phase

    static func covers(_ point: CLLocationCoordinate2D) -> Bool {
        (40.5...40.95).contains(point.latitude) && (-74.15 ... -73.7).contains(point.longitude)
    }

    var body: some View {
        Section {
            Button {
                expanded.toggle()
            } label: {
                HStack {
                    Label("Citi Bike", systemImage: "bicycle").font(.headline)
                    Spacer()
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                }
            }
            .accessibilityValue(expanded ? Text("Expanded") : Text("Collapsed"))
            if expanded {
                if let result {
                    if result.failed {
                        Button("Couldn’t refresh stations. Try again") { refresh += 1 }
                    } else if result.stations.isEmpty {
                        Text("No Citi Bike stations near the map center.")
                    }
                    ForEach(result.stations) { station in
                        Button {
                            let site = station.site
                            let item = MKMapItem(location: CLLocation(latitude: site.lat, longitude: site.lon), address: nil)
                            item.name = "Citi Bike · \(site.name)"
                            onSelect(item)
                        } label: {
                            stationRow(station)
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Shows this station on the map for directions.")
                    }
                } else {
                    ProgressView("Finding stations…")
                }
                Link("Station data from Citi Bike", destination: URL(string: "https://citibikenyc.com/system-data")!)
                    .font(.caption)
            }
        }
        .task(id: "\(expanded)-\(phase)-\(refresh)-\(center.latitude)-\(center.longitude)") {
            guard expanded, phase == .active else { return }
            while !Task.isCancelled {
                let next = await service.nearby(center)
                guard !Task.isCancelled else { return }
                result = next
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    private func stationRow(_ station: CitiBikeStation) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 5) {
                Text(station.site.name).font(.headline)
                TimelineView(.periodic(from: .now, by: 15)) { context in
                    VStack(alignment: .leading, spacing: 4) {
                        switch station.availability(at: context.date) {
                        case .unknown: Text("No availability report")
                        case .stale: Text("Report out of date").foregroundStyle(.secondary)
                        case .closed: Text("Station out of service")
                        case let .active(bikes, docks):
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 16) { counts(bikes, docks) }.fixedSize()
                                VStack(alignment: .leading) { counts(bikes, docks) }
                            }
                        }
                        Text("\(Units.formatDistance(meters: station.distance)) from map center")
                            .font(.caption).foregroundStyle(.secondary)
                        if let updated = station.updated, updated <= context.date {
                            Text("Updated \(updated, style: .relative) ago")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .font(.subheadline)
            }
            Spacer()
            Image(systemName: "map").foregroundStyle(.tint).accessibilityHidden(true)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func counts(_ bikes: Int?, _ docks: Int?) -> some View {
        if let bikes { Text("Bikes: \(bikes)") } else { Text("Rentals paused") }
        if let docks { Text("Docks: \(docks)") } else { Text("Returns paused") }
    }
}
