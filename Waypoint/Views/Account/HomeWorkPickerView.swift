import CoreLocation
import MapKit
import SwiftUI

/// Settings → Home (or Work): search for an address, use where you are now, pick a saved
/// place, or remove it — the way Apple Maps sets them. Whatever is chosen is stored as a
/// favorite with the role, so iCloud sync, Siri and CarPlay pick it up unchanged.
struct HomeWorkPickerView: View {
    let role: FavoritePlace.Role
    var favorites: FavoritesStore

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var completer = SearchCompleterService()
    @State private var isWorking = false
    @State private var errorMessage: String?

    private var current: FavoritePlace? { favorites.favorite(with: role) }

    var body: some View {
        List {
            if let current {
                Section("Current \(role.title)") {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(current.displayTitle)
                        if !current.subtitle.isEmpty {
                            Text(current.subtitle).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("\(role.rawValue)CurrentAddress")
                    Button("Remove \(role.title)", role: .destructive) {
                        favorites.setRole(role, for: nil)
                    }
                    .accessibilityIdentifier("\(role.rawValue)RemoveButton")
                }
            }

            if query.isEmpty {
                Section {
                    Button {
                        Task { await useCurrentLocation() }
                    } label: {
                        Label("Current Location", systemImage: "location.fill")
                    }
                    .disabled(isWorking)
                    .accessibilityIdentifier("\(role.rawValue)UseCurrentLocation")
                }
                let others = favorites.favorites.filter { $0.id != current?.id }
                if !others.isEmpty {
                    Section("Favorites") {
                        ForEach(others) { favorite in
                            Button {
                                favorites.setRole(role, for: favorite)
                                dismiss()
                            } label: {
                                suggestionLabel(favorite.displayTitle, favorite.subtitle)
                            }
                        }
                    }
                }
            } else {
                Section {
                    ForEach(completer.suggestions, id: \.self) { suggestion in
                        Button {
                            Task { await choose(suggestion) }
                        } label: {
                            suggestionLabel(suggestion.title, suggestion.subtitle)
                        }
                    }
                }
            }

            if let errorMessage {
                Text(errorMessage).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle(role.title)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search for an address")
        .onChange(of: query) { _, new in completer.updateQuery(new) }
        .overlay { if isWorking { ProgressView() } }
    }

    private func suggestionLabel(_ title: String, _ subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).foregroundStyle(.primary)
            if !subtitle.isEmpty { Text(subtitle).font(.footnote).foregroundStyle(.secondary) }
        }
    }

    private func choose(_ suggestion: MKLocalSearchCompletion) async {
        isWorking = true
        defer { isWorking = false }
        guard let item = try? await MKLocalSearch(request: .init(completion: suggestion)).start().mapItems.first else {
            errorMessage = "Couldn't find that address. Try another."
            return
        }
        let coordinate = item.placemark.coordinate
        favorites.setRole(role, title: suggestion.title, subtitle: suggestion.subtitle,
                          latitude: coordinate.latitude, longitude: coordinate.longitude)
        dismiss()
    }

    private func useCurrentLocation() async {
        guard let location = CLLocationManager().location else {
            errorMessage = "Your location isn't available. Allow location access, or search for the address."
            return
        }
        isWorking = true
        defer { isWorking = false }
        let placemark = try? await CLGeocoder().reverseGeocodeLocation(location).first
        let street = [placemark?.subThoroughfare, placemark?.thoroughfare].compactMap { $0 }.joined(separator: " ")
        let title = street.isEmpty ? (placemark?.name ?? "Current Location") : street
        let subtitle = [placemark?.locality, placemark?.administrativeArea].compactMap { $0 }.joined(separator: ", ")
        favorites.setRole(role, title: title, subtitle: subtitle,
                          latitude: location.coordinate.latitude, longitude: location.coordinate.longitude)
        dismiss()
    }
}
