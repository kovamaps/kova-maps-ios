import CoreLocation
import Foundation
import Observation

/// Drives the home card's "Around Me" quick-category grid: tapping Gas/Food/EV Charging runs a
/// real Google Places Nearby Search around the user's current location, not a canned list.
@Observable
@MainActor
final class AroundMeViewModel {
    enum Category: String, CaseIterable, Identifiable {
        case gas, food, evCharging

        var id: String { rawValue }

        var title: String {
            switch self {
            case .gas: "Gas"
            case .food: "Food"
            case .evCharging: "EV Charging"
            }
        }

        var symbol: String {
            switch self {
            case .gas: "fuelpump.fill"
            case .food: "fork.knife"
            case .evCharging: "bolt.car.fill"
            }
        }

        var includedTypes: [String] {
            switch self {
            case .gas: ["gas_station"]
            case .food: ["restaurant"]
            case .evCharging: ["electric_vehicle_charging_station"]
            }
        }
    }

    private(set) var selectedCategory: Category?
    private(set) var results: [DetailedPlace] = []
    private var loadGeneration = 0
    private(set) var isLoading = false
    private(set) var errorMessage: String?

    private let service = GooglePlacesService()
    private var searchTask: Task<Void, Never>?

    /// Tapping the already-open category collapses the grid back down, matching how the rest
    /// of the home card's "see all" chevrons toggle rather than stacking new state.
    func select(_ category: Category, near coordinate: CLLocationCoordinate2D) {
        searchTask?.cancel()
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = false
        guard selectedCategory != category else {
            selectedCategory = nil
            results = []
            errorMessage = nil
            return
        }
        selectedCategory = category
        results = []
        errorMessage = nil
        searchTask = Task {
            guard !Task.isCancelled else { return }
            isLoading = true
            defer { if generation == loadGeneration { isLoading = false } }
            do {
                // A list of names and pins: Apple answers it for free, and opening a result
                // still builds the full Google card. Google's Pro Nearby Search is the fallback
                // when Apple has nothing here.
                var places = (try? await ApplePlacesService().searchNearby(
                    includedTypes: category.includedTypes, coordinate: coordinate, radius: 8000, maxResults: 10
                )) ?? []
                if places.isEmpty, !Task.isCancelled {
                    places = try await service.searchNearby(
                        includedTypes: category.includedTypes, coordinate: coordinate, radius: 8000, maxResults: 10
                    )
                }
                // Rural areas: widen once to Google's 50 km maximum rather than showing nothing.
                if places.isEmpty, !Task.isCancelled {
                    places = try await service.searchNearby(
                        includedTypes: category.includedTypes, coordinate: coordinate, radius: 50_000, maxResults: 10
                    )
                }
                if Task.isCancelled { return }
                results = places.filtered(primarilyOf: category.includedTypes)
            } catch {
                if Task.isCancelled { return }
                errorMessage = "Couldn't load nearby \(category.title.lowercased())."
            }
        }
    }

    func photoURL(for place: DetailedPlace, maxWidthPx: Int = 400) -> URL? {
        // The cover photo through the shared cached endpoint (`PlacePhoto`); an Apple result is
        // matched to its Google place first, so it gets a photo before it's tapped too.
        PlacePhoto.url(for: place, maxWidthPx: maxWidthPx)
    }
}
