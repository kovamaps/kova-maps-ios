import SwiftUI

/// Bounds come from the caller so Settings never needs to own or move the map camera.
struct OfflineMapsSection: View {
    var currentBounds: OfflineMapBounds? = nil
    @State private var service = OfflineMapsService.shared
    @State private var pendingDownload: OfflineMapBounds?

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
                    .disabled(service.isDownloading)
                    // Asked first: a zoomed-out map is a large download, maybe over cellular, and
                    // a download in progress can't be stopped.
                    .confirmationDialog("Download this map area?",
                                        isPresented: Binding(get: { pendingDownload != nil }, set: { if !$0 { pendingDownload = nil } }),
                                        titleVisibility: .visible, presenting: pendingDownload) { bounds in
                        Button("Download") { Task { await service.download(name: "Current area", bounds: bounds) } }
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
}
