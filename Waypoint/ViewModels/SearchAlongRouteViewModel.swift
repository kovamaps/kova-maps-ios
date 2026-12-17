import CoreLocation
import Observation

/// Finds places on the road ahead during a trip: gas, food, coffee and the rest, as Google's
/// and Apple's "search along route" do.
///
/// The route ahead is searched at up to three points (the next few minutes, the next quarter
/// hour, and well down the road), and every result is placed against the route: how far ahead
/// it is and how far off to the side. Anything more than 2.5 km off is dropped and the rest are
/// listed nearest first. It used to search one point a third of the way along, so a 40 mile
/// trip offered eight places around a single exit and nothing near the car.
///
/// Only the nearest point is a paid Google search, as before, so the stops the driver is most
/// likely to take keep their ratings and hours. The further points use Apple's search, which
/// is free.
@Observable
@MainActor
final class SearchAlongRouteViewModel {
    enum Category: String, CaseIterable, Identifiable {
        case gas, food, coffee, groceries, restStops, evCharging, parking, hotels

        var id: String { rawValue }

        var label: String {
            switch self {
            case .gas: "Gas"
            case .food: "Food"
            case .coffee: "Coffee"
            case .groceries: "Groceries"
            case .restStops: "Rest Stops"
            case .evCharging: "EV Charging"
            case .parking: "Parking"
            case .hotels: "Hotels"
            }
        }

        var symbol: String {
            switch self {
            case .gas: "fuelpump.fill"
            case .food: "fork.knife"
            case .coffee: "cup.and.saucer.fill"
            case .groceries: "cart.fill"
            case .restStops: "figure.walk"
            case .evCharging: "bolt.car.fill"
            case .parking: "parkingsign"
            case .hotels: "bed.double.fill"
            }
        }

        /// Google's place type first; Apple's search is given the same words with spaces.
        var placeTypes: [String] {
            switch self {
            case .gas: ["gas_station"]
            case .food: ["restaurant"]
            case .coffee: ["cafe"]
            case .groceries: ["grocery_store"]
            case .restStops: ["rest_stop"]
            case .evCharging: ["electric_vehicle_charging_station"]
            case .parking: ["parking"]
            case .hotels: ["hotel"]
            }
        }
    }

    struct Result: Identifiable {
        let place: DetailedPlace
        let position: AlongRoute.Position
        var id: String { place.id }
    }

    private(set) var selectedCategory: Category?
    private(set) var results: [Result] = []
    private var loadGeneration = 0
    private(set) var isLoading = false
    private(set) var errorMessage: String?

    private let service = GooglePlacesService()
    private let freeService = ApplePlacesService()
    private var searchTask: Task<Void, Never>?

    func select(_ category: Category, along remainingCoordinates: [CLLocationCoordinate2D]) {
        searchTask?.cancel()
        searchTask = Task { _ = await search(category, along: remainingCoordinates) }
    }

    /// The same search, awaited: the car's lists are built once the results are in.
    @discardableResult
    func search(_ category: Category, along remainingCoordinates: [CLLocationCoordinate2D]) async -> [Result] {
        guard !Task.isCancelled else { return [] }
        loadGeneration += 1
        let generation = loadGeneration
        selectedCategory = category
        isLoading = true
        errorMessage = nil
        results = []
        defer { if generation == loadGeneration { isLoading = false } }

        let points = AlongRoute.samplePoints(on: remainingCoordinates)
        guard let nearest = points.first else {
            errorMessage = "Not enough of the route left to search ahead."
            return []
        }
        var places: [DetailedPlace] = []
        var failed = false
        do {
            places = try await service.searchNearby(includedTypes: category.placeTypes, coordinate: nearest,
                                                    radius: 4000, maxResults: 8)
        } catch {
            failed = true
        }
        guard !Task.isCancelled, generation == loadGeneration else { return [] }
        // Apple's search fills in when Google's has nothing or is unreachable, and covers
        // the points further down the road.
        let free = freeService
        let further = places.isEmpty ? points : Array(points.dropFirst())
        for point in further {
            let more = (try? await free.searchNearby(includedTypes: category.placeTypes, coordinate: point,
                                                     radius: 5000, maxResults: 8)) ?? []
            guard !Task.isCancelled, generation == loadGeneration else { return [] }
            places += more
        }
        results = Self.ranked(places, along: remainingCoordinates)
        if results.isEmpty {
            errorMessage = failed && places.isEmpty ? "Couldn't search along the route."
                                                    : "No \(category.label.lowercased()) found ahead."
        }
        return results
    }

    /// Places on the way, nearest first, each one once. The same station comes back from
    /// neighbouring searches and from both sources; the first copy (Google's, with its rating)
    /// is the one kept.
    nonisolated static func ranked(_ places: [DetailedPlace], along route: [CLLocationCoordinate2D],
                                   limit: Int = 20) -> [Result] {
        var kept: [Result] = []
        for place in places {
            guard let coordinate = place.coordinate,
                  let position = AlongRoute.position(of: coordinate, on: route),
                  position.metresOff <= AlongRoute.maximumMetresOff else { continue }
            let name = place.displayName?.text.lowercased() ?? ""
            let isRepeat = kept.contains { other in
                guard let otherCoordinate = other.place.coordinate else { return false }
                let apart = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
                    .distance(from: CLLocation(latitude: otherCoordinate.latitude, longitude: otherCoordinate.longitude))
                return other.place.id == place.id || (apart < 120 && (other.place.displayName?.text.lowercased() ?? "") == name)
            }
            if !isRepeat { kept.append(Result(place: place, position: position)) }
        }
        return Array(kept.sorted { $0.position.metresAhead < $1.position.metresAhead }.prefix(limit))
    }

    func photoURL(photoName: String, maxWidthPx: Int) -> URL? {
        service.photoURL(photoName: photoName, maxWidthPx: maxWidthPx)
    }

    func photoURL(for place: DetailedPlace, maxWidthPx: Int = 400) -> URL? {
        // The cover photo through the shared cached endpoint (`PlacePhoto`); an Apple result is
        // matched to its Google place first, so it gets a photo before it's tapped too.
        PlacePhoto.url(for: place, maxWidthPx: maxWidthPx)
    }
}
