import MapKit
import SwiftUI

struct CitiBikeSection: View {
    let center: CLLocationCoordinate2D
    var service = CitiBikeService.shared
    let onSelect: (MKMapItem) -> Void
    @State private var expanded = false
    @State private var result: CitiBikeService.Result?
    @State private var refresh = 0
    @State private var isForeground = PhoneScreen.showsApp

    static func covers(_ point: CLLocationCoordinate2D) -> Bool {
        (40.5...40.95).contains(point.latitude) && (-74.15 ... -73.7).contains(point.longitude)
    }

    var body: some View {
        Section {
            Button {
                expanded.toggle()
            } label: {
                HStack {
                    Label("Bike share", systemImage: "bicycle").font(.headline)
                    Spacer()
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                }
            }
            .accessibilityValue(expanded ? Text("Expanded") : Text("Collapsed"))
            if expanded {
                if let result {
                    if result.failed {
                        Button("Couldn’t refresh bike share stations. Try again") { refresh += 1 }
                    } else if result.stations.isEmpty {
                        Text("No bike share stations near the map center.")
                    }
                    ForEach(result.stations) { station in
                        Button {
                            let site = station.site
                            let item = MKMapItem(location: CLLocation(latitude: site.lat, longitude: site.lon), address: nil)
                            item.name = String(localized: "Bike share · \(site.name)")
                            onSelect(item)
                        } label: {
                            stationRow(station)
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Shows this station on the map for directions.")
                    }
                } else {
                    ProgressView("Finding bike share stations…")
                }
                Link("Station data: Lyft GBFS feed", destination: CitiBikeService.discoveryURL)
                    .font(.caption)
            }
        }
        // Not `scenePhase`, which content in the search sheet doesn't reliably see change.
        .tracksForeground($isForeground)
        .task(id: refreshID) {
            guard expanded, isForeground else { return }
            let next = await service.nearby(center)
            guard !Task.isCancelled else { return }
            result = next
        }
        .task(id: expanded && isForeground) {
            guard expanded, isForeground else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(CitiBikeService.pollInterval)) } catch { return }
                refresh += 1
            }
        }
    }

    // Ignore small camera movements. Ranking still uses the actual map center.
    // Being on screen is part of it: leaving calls a request off, and coming back asks again.
    private var refreshID: String {
        let lat = (center.latitude * 1_000).rounded()
        let lon = (center.longitude * 1_000).rounded()
        return "\(expanded)-\(isForeground)-\(refresh)-\(lat)-\(lon)"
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
                        case let .active(bikes, ebikes, docks):
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 16) { counts(bikes, ebikes, docks) }.fixedSize()
                                VStack(alignment: .leading) { counts(bikes, ebikes, docks) }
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

    @ViewBuilder private func counts(_ bikes: Int?, _ ebikes: Int?, _ docks: Int?) -> some View {
        if let bikes, let ebikes {
            Text("Classic: \(bikes)")
            Text("E-bikes: \(ebikes)")
        } else if let bikes {
            Text("Bikes: \(bikes)")
        } else {
            Text("Rentals paused")
        }
        if let docks { Text("Docks: \(docks)") } else { Text("Returns paused") }
    }
}
