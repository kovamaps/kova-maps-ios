import MapKit
import SwiftUI

/// Quick search from the side rail: type, pick, and the map flies there.
///
/// Deliberately thinner than the main search sheet — no shelves, no guides, no history. From a
/// drive screen the question is "where is that", and anything more is something to do parked.
struct DriveSearchSheet: View {
    let region: MKCoordinateRegion?
    let onPick: (MKMapItem) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var completer = SearchCompleterService()
    @State private var query = ""
    @State private var isResolving = false
    @FocusState private var isFieldFocused: Bool

    var body: some View {
        NavigationStack {
            List {
                ForEach(completer.suggestions, id: \.self) { suggestion in
                    Button {
                        Task { await resolve(suggestion) }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(suggestion.title)
                                .foregroundStyle(.primary)
                            if !suggestion.subtitle.isEmpty {
                                Text(suggestion.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .listStyle(.plain)
            .overlay {
                if isResolving {
                    ProgressView()
                } else if query.isEmpty {
                    ContentUnavailableView("Search the map", systemImage: "magnifyingglass")
                } else if completer.suggestions.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search places")
            .searchFocused($isFieldFocused)
            .onChange(of: query) { _, fragment in
                completer.updateQuery(fragment)
            }
            .onAppear {
                if let region { completer.updateRegion(region) }
                isFieldFocused = true
            }
            .navigationTitle("Search")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                        .accessibilityIdentifier("driveSearchCancel")
                }
            }
        }
    }

    private func resolve(_ suggestion: MKLocalSearchCompletion) async {
        isResolving = true
        defer { isResolving = false }
        let request = MKLocalSearch.Request(completion: suggestion)
        if let region { request.region = region }
        guard let item = try? await MKLocalSearch(request: request).start().mapItems.first else { return }
        onPick(item)
        dismiss()
    }
}
