import SwiftUI

struct LivePOIRows: View {
    let query: String
    @Environment(\.scenePhase) private var phase
    @State private var pending = false
    @State private var results: LivePOI?
    @State private var failed = false

    var body: some View {
        if let token = Bundle.main.object(forInfoDictionaryKey: "MBXAccessToken") as? String,
           let request = LivePOI.request(query, token: token), phase == .active {
            VStack(alignment: .leading) {
                Button("Search NYC live with Mapbox") { pending = true }
                    .disabled(pending)
                if pending { ProgressView() }
                if failed { Text("Live search unavailable.") }
                if let results {
                    if results.features.isEmpty { Text("No live matches.") }
                    ForEach(Array(results.features.prefix(5).enumerated()), id: \.offset) { _, feature in
                        let p = feature.properties
                        DisclosureGroup {
                            Text(verbatim: [p.full_address ?? p.place_formatted, p.poi_category?.joined(separator: ", "),
                                p.metadata?.open_hours, p.metadata?.phone, p.metadata?.website]
                                .compactMap { $0 }.joined(separator: "\n"))
                        } label: { Text(verbatim: p.name) }
                    }
                    Text(verbatim: results.attribution).font(.caption)
                }
            }
            .task(id: pending) {
                guard pending else { return }
                failed = false
                results = nil
                do {
                    let response = try await LivePOI.fetch(request)
                    guard !Task.isCancelled else { return }
                    results = response
                } catch {
                    guard !Task.isCancelled else { return }
                    failed = true
                }
                pending = false
            }
            .onDisappear { pending = false; results = nil; failed = false }
        }
    }
}
