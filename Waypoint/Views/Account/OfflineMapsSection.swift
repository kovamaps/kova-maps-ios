import CoreLocation
import SwiftUI

/// Bounds come from the caller so Settings never needs to own or move the map camera.
struct OfflineMapsSection: View {
    var currentBounds: OfflineMapBounds? = nil
    @State private var service = OfflineMapsService.shared
    @State private var pendingDownload: OfflineMapBounds?
    /// Set on the Download tap, before the area is named: the service only counts as downloading
    /// once that lookup returns, so a second tap in between would start a second download.
    @State private var isStarting = false

    var body: some View {
        List {
            Section {
                ForEach(service.regions) { region in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(region.name)
                        if let progress = region.progress {
                            ProgressView(value: progress)
                            Text("Downloading… \(region.formattedSize)")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text(region.formattedSize + " · " + (region.completedDate?.formatted(date: .abbreviated, time: .omitted) ?? "Incomplete"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .swipeActions {
                        if region.progress == nil {
                            Button("Delete", role: .destructive) { Task { await service.remove(id: region.id) } }
                        }
                    }
                }
                if service.regions.isEmpty { Text("No downloaded maps").foregroundStyle(.secondary) }
            } footer: {
                Text("Downloaded maps include the Standard map. Satellite imagery, live traffic and new route calculations need a connection. Downloads continue while Kova Maps is open.")
            }
            if let currentBounds = currentBounds ?? service.lastMapBounds {
                Section {
                    Button("Download Map Area", systemImage: "arrow.down.circle") {
                        pendingDownload = currentBounds
                    }
                    .tint(.settingsAction)
                    .disabled(service.isDownloading || isStarting)
                    // Asked first: a zoomed-out map is a large download, maybe over cellular, and
                    // a download in progress can't be stopped.
                    .confirmationDialog("Download this map area?",
                                        isPresented: Binding(get: { pendingDownload != nil }, set: { if !$0 { pendingDownload = nil } }),
                                        titleVisibility: .visible, presenting: pendingDownload) { bounds in
                        Button("Download") {
                            guard !isStarting, !service.isDownloading else { return }
                            isStarting = true
                            Task {
                                _ = await service.download(name: await Self.areaName(for: bounds), bounds: bounds)
                                isStarting = false
                            }
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: { bounds in
                        Text(OfflineMapsService.estimate(for: bounds)
                             + ". Large areas can take hundreds of megabytes; Wi-Fi is best. A download can't be stopped once started, but the map can be deleted after.")
                    }
                } footer: {
                    Text((self.currentBounds == nil ? "The area the map last showed. " : "")
                         + OfflineMapsService.estimate(for: currentBounds))
                }
            }
            if let error = service.errorMessage {
                Section { Text(error).foregroundStyle(.red) }
            }
        }
        .navigationTitle("Offline Maps")
        .navigationBarTitleDisplayMode(.inline)
        .task { await service.refresh() }
    }

    /// A name a person can tell one download from another by: the town or district at the
    /// middle of the area that's actually downloaded, as Apple Maps names its offline maps.
    /// Offline or with no answer, the date and the area's middle in coordinates.
    static func areaName(for bounds: OfflineMapBounds) async -> String {
        let box = bounds.clamped
        let middle = CLLocation(latitude: (box.south + box.north) / 2,
                                longitude: OfflineMapBounds.longitude((box.west + box.east) / 2))
        if let place = try? await CLGeocoder().reverseGeocodeLocation(middle).first,
           let name = place.locality ?? place.subAdministrativeArea ?? place.administrativeArea ?? place.country {
            if let area = place.subLocality, area != name { return "\(area), \(name)" }
            return name
        }
        let latitude = middle.coordinate.latitude.formatted(.number.precision(.fractionLength(2)))
        let longitude = middle.coordinate.longitude.formatted(.number.precision(.fractionLength(2)))
        return "Area near \(latitude)°, \(longitude)°"
    }
}
