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
    /// The address or location lookup in flight. A new pick or leaving the screen cancels it,
    /// so a slow earlier lookup can't land after (and overwrite) a later choice.
    @State private var lookup: Task<Void, Never>?
    /// A favorite that already holds the other role, waiting for the user to confirm the move.
    @State private var pendingMove: FavoritePlace?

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
                        lookup?.cancel()
                        favorites.setRole(role, for: nil)
                    }
                    .accessibilityIdentifier("\(role.rawValue)RemoveButton")
                }
            }

            if query.isEmpty {
                Section {
                    Button {
                        start { await useCurrentLocation() }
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
                                lookup?.cancel()
                                if favorites.conflictingRole(setting: role, on: favorite) != nil {
                                    pendingMove = favorite
                                } else {
                                    favorites.setRole(role, for: favorite)
                                    dismiss()
                                }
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
                            start { await choose(suggestion) }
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
        .onDisappear { lookup?.cancel() }
        .confirmationDialog(moveTitle, isPresented: Binding(get: { pendingMove != nil }, set: { if !$0 { pendingMove = nil } }),
                            titleVisibility: .visible) {
            Button("Use as \(role.title)") {
                if let pendingMove { favorites.setRole(role, for: pendingMove) }
                pendingMove = nil
                dismiss()
            }
            Button("Cancel", role: .cancel) { pendingMove = nil }
        }
    }

    private var moveTitle: String {
        guard let pendingMove, let other = favorites.conflictingRole(setting: role, on: pendingMove) else { return "" }
        return "\(pendingMove.displayTitle) is your \(other.title). Make it \(role.title) instead? \(other.title) will be cleared."
    }

    private func start(_ work: @escaping @MainActor () async -> Void) {
        lookup?.cancel()
        lookup = Task { await work() }
    }

    private func save(title: String, subtitle: String, coordinate: CLLocationCoordinate2D) {
        guard !Task.isCancelled else { return }
        errorMessage = nil
        favorites.setRole(role, title: title, subtitle: subtitle,
                          latitude: coordinate.latitude, longitude: coordinate.longitude)
        dismiss()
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
        let item = try? await MKLocalSearch(request: .init(completion: suggestion)).start().mapItems.first
        guard !Task.isCancelled else { return }
        guard let item else {
            errorMessage = "Couldn't find that address. Try another."
            return
        }
        save(title: suggestion.title, subtitle: suggestion.subtitle, coordinate: item.location.coordinate)
    }

    private func useCurrentLocation() async {
        isWorking = true
        defer { isWorking = false }
        guard let location = await FreshLocation.fix() else {
            guard !Task.isCancelled else { return }
            errorMessage = "Your location isn't available. Allow location access, or search for the address."
            return
        }
        let item = try? await MKReverseGeocodingRequest(location: location)?.mapItems.first
        guard !Task.isCancelled else { return }
        let street = item?.address?.shortAddress ?? item?.name
        let title = (street?.isEmpty ?? true) ? "Current Location" : street!
        let subtitle = item?.addressRepresentations?.cityWithContext ?? ""
        save(title: title, subtitle: subtitle, coordinate: location.coordinate)
    }
}

/// A location fix good enough to save as Home or Work: recent and tight. `CLLocationManager()
/// .location` can hand back a cached fix from hours ago, miles away.
enum FreshLocation {
    static let maxAge: TimeInterval = 60
    static let maxAccuracy: CLLocationAccuracy = 100

    static func isAcceptable(_ location: CLLocation, now: Date = .now) -> Bool {
        location.horizontalAccuracy >= 0 && location.horizontalAccuracy <= maxAccuracy
            && now.timeIntervalSince(location.timestamp) <= maxAge
    }

    /// Waits up to `timeout` for a fix that passes `isAcceptable`, or nil.
    static func fix(timeout: Duration = .seconds(10)) async -> CLLocation? {
        await withTaskGroup(of: CLLocation?.self) { group in
            group.addTask {
                do {
                    for try await update in CLLocationUpdate.liveUpdates() {
                        if Task.isCancelled { return nil }
                        if update.authorizationDenied || update.authorizationRestricted { return nil }
                        if let location = update.location, isAcceptable(location) { return location }
                    }
                } catch {}
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}
