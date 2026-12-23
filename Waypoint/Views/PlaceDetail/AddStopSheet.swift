import MapKit
import SwiftUI

/// A small search screen for picking a stop to insert into the active route. Kept independent
/// of the main `SearchViewModel` — that drives the whole home/search sheet's state, and this is
/// a self-contained, one-shot "pick a place" flow that hands the result back.
///
/// Rendered *inline* inside the directions sheet rather than presented as its own sheet. It was a
/// nested `.sheet`, and on this SDK presenting a sheet from content that is already sheet-presented
/// creates the window but never renders anything into it — an accessibility dump showed a
/// full-size second window containing three empty containers and no search field. Apple Maps
/// pushes this screen inside the same sheet anyway.
///
/// Before anything is typed it lists Home, Work, the other favourites and the latest searches,
/// one tap each. It opened on a blank list, and the stop people most often add is one of those.
struct AddStopSheet: View {
    /// A saved or recent place offered before a search is typed.
    struct Suggestion: Identifiable {
        let id: String
        let title: String
        let subtitle: String
        let symbol: String
        let coordinate: CLLocationCoordinate2D

        var mapItem: MKMapItem {
            let item = MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
            item.name = title
            return item
        }

        /// Favourites first (Home and Work lead that list already), then recent searches,
        /// without the same spot twice.
        static func list(favorites: [FavoritePlace], recents: [RecentSearch], limit: Int = 12) -> [Suggestion] {
            var list: [Suggestion] = favorites.map {
                Suggestion(id: "f-\($0.id)", title: $0.displayTitle, subtitle: $0.subtitle,
                           symbol: $0.role == .home ? "house.fill" : $0.role == .work ? "briefcase.fill" : "star.fill",
                           coordinate: $0.coordinate)
            }
            for recent in recents {
                let isRepeat = list.contains {
                    abs($0.coordinate.latitude - recent.latitude) < 0.0005 && abs($0.coordinate.longitude - recent.longitude) < 0.0005
                }
                if !isRepeat {
                    list.append(Suggestion(id: "r-\(recent.id)", title: recent.title, subtitle: recent.subtitle,
                                           symbol: "clock", coordinate: recent.coordinate))
                }
            }
            return Array(list.prefix(limit))
        }
    }

    let currentRegion: MKCoordinateRegion?
    var suggestions: [Suggestion] = []
    let onCancel: () -> Void
    let onAdd: (MKMapItem) -> Void

    @State private var completerService = SearchCompleterService()
    @State private var queryText = ""
    @State private var isResolving = false
    /// The pick being looked up. Ended with the sheet: cancelled on a slow network, the stop
    /// still came back afterwards and was added to a drive under way.
    @State private var resolving: Task<Void, Never>?
    /// Which lookup the spinner is for: one let go of doesn't end the next one's.
    @State private var lookup = 0
    /// `.searchable(isPresented:)` needs a binding it can actually write back to — passing
    /// `.constant(true)` left SwiftUI unable to drive its own presentation state and the search
    /// field never materialised, so the sheet opened onto an empty list.
    @State private var isSearchPresented = true

    var body: some View {
        NavigationStack {
            List {
                if queryText.trimmingCharacters(in: .whitespaces).isEmpty {
                    ForEach(suggestions) { suggestion in
                        Button {
                            dropLookup()
                            onAdd(suggestion.mapItem)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: suggestion.symbol)
                                    .foregroundStyle(.tint)
                                    .frame(width: 28)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(suggestion.title).foregroundStyle(.primary).lineLimit(1)
                                    if !suggestion.subtitle.isEmpty {
                                        Text(suggestion.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                            }
                        }
                        .accessibilityIdentifier("addStopSuggestion-\(suggestion.id)")
                    }
                }
                ForEach(completerService.suggestions, id: \.title) { suggestion in
                    Button {
                        // Said here, not when the task gets going: a second tap before then
                        // left the first lookup running with nothing to cancel it.
                        guard !isResolving else { return }
                        isResolving = true
                        lookup += 1
                        let mine = lookup
                        resolving = Task {
                            await resolve(suggestion)
                            if lookup == mine { isResolving = false }
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(suggestion.title).foregroundStyle(.primary)
                            if !suggestion.subtitle.isEmpty {
                                Text(suggestion.subtitle).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .disabled(isResolving)
                }
            }
            .listStyle(.plain)
            .searchable(text: $queryText, isPresented: $isSearchPresented, prompt: "Search for a stop")
            .onChange(of: queryText) { _, newValue in
                // Cleared for another search: the last pick is no longer wanted.
                if newValue.isEmpty { dropLookup() }
                completerService.updateQuery(newValue)
            }
            .navigationTitle("Add Stop")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dropLookup()
                        onCancel()
                    }
                }
            }
            .overlay {
                if isResolving {
                    ProgressView()
                }
            }
        }
        .onDisappear { dropLookup() }
        .onAppear {
            if let currentRegion {
                completerService.updateRegion(currentRegion)
            }
        }
    }

    private func dropLookup() {
        resolving?.cancel()
        lookup += 1
        isResolving = false
    }

    private func resolve(_ completion: MKLocalSearchCompletion) async {
        let request = MKLocalSearch.Request(completion: completion)
        do {
            let response = try await MKLocalSearch(request: request).start()
            if !Task.isCancelled, let item = response.mapItems.first {
                onAdd(item)
            }
        } catch {
            // Silent — the user can just try another result or cancel.
        }
    }
}
