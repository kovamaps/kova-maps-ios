import CoreLocation
import Foundation
import Observation

/// The "Guides" shelf on the search page.
///
/// Apple's guides are licensed editorial — Time Out, The Infatuation, Lonely Planet — and none of
/// that is available through any public API. So these are not pretending to be editorial: each
/// guide is a themed collection assembled from the highest-rated nearby places of a given type,
/// and the UI says so. The cover photo, the count and every place inside are real.
@Observable
@MainActor
final class GuidesViewModel {
    struct Guide: Identifiable {
        let id: String
        let title: String
        /// What the guide is actually built from, shown on the card so it never reads as a
        /// hand-written editorial blurb.
        let subtitle: String
        let symbol: String
        let places: [DetailedPlace]

        var coverPlace: DetailedPlace? { places.first }
    }

    private(set) var guides: [Guide] = []
    private(set) var isLoading = false

    private let service: any NearbyPlaceSearching

    init(service: any NearbyPlaceSearching = NearbyPlaceSource.forGuides) {
        self.service = service
    }
    private var lastLoadedCenter: CLLocationCoordinate2D?
    /// The load on its way. A second ask for the same place waits for it, and one it overtook
    /// changes nothing when it lands: a slow city's guides used to replace the one being looked at.
    @ObservationIgnored private var pending: (id: Int, center: CLLocationCoordinate2D)?
    @ObservationIgnored private var loads = 0

    /// Themes chosen to match the kinds of collection Apple surfaces, but each one maps to a
    /// concrete set of Google place types so nothing here is editorial judgement.
    private static let themes: [(id: String, title: String, symbol: String, types: [String])] = [
        (id: "coffee", title: "Great Coffee", symbol: "cup.and.saucer.fill",
         types: ["cafe", "coffee_shop"]),
        (id: "dinner", title: "Dinner Tonight", symbol: "fork.knife",
         types: ["restaurant", "fine_dining_restaurant"]),
        (id: "outdoors", title: "Parks & Outdoors", symbol: "leaf.fill",
         types: ["park", "hiking_area", "garden"]),
        (id: "nightlife", title: "Nightlife", symbol: "moon.stars.fill",
         types: ["bar", "night_club"]),
        (id: "culture", title: "Arts & Culture", symbol: "building.columns.fill",
         types: ["museum", "art_gallery", "performing_arts_theater"])
    ]

    func loadIfNeeded(around coordinate: CLLocationCoordinate2D) async {
        if let last = lastLoadedCenter, last.distance(to: coordinate) < 1000, !guides.isEmpty {
            // Back before the other place's guides came: these still stand.
            pending = nil
            isLoading = false
            return
        }
        if let pending, pending.center.distance(to: coordinate) < 1000 { return }
        loads += 1
        let load = loads
        pending = (load, coordinate)
        isLoading = true

        // Each theme is one billed nearby search, so they run concurrently and lean on the
        // service's existing 10-minute cache rather than refetching per scroll.
        let loaded = await withTaskGroup(of: (Int, [DetailedPlace]).self) { group in
            for (index, theme) in Self.themes.enumerated() {
                group.addTask { [service] in
                    let places = (try? await service.searchNearby(
                        includedTypes: theme.types,
                        coordinate: coordinate,
                        radius: 4000,
                        maxResults: 12,
                        primaryTypesOnly: true,
                        longLived: false
                    )) ?? []
                    return (index, places)
                }
            }
            var results: [Int: [DetailedPlace]] = [:]
            for await (index, places) in group { results[index] = places }
            return results
        }

        guard pending?.id == load else { return }
        pending = nil
        isLoading = false
        lastLoadedCenter = coordinate
        guides = Self.themes.enumerated().compactMap { index, theme in
            let ranked = (loaded[index] ?? [])
                // Google's popularity order, as returned: the shelf call no longer carries
                // ratings (they are an Enterprise field — see the proxy's Pro-tier Nearby mask).
                // A cover card with no photo looks broken, so those still drop out.
                .filter { $0.photos?.isEmpty == false }

            // Below three places it isn't a collection, it's a search result.
            guard ranked.count >= 3 else { return nil }

            return Guide(
                id: theme.id,
                title: theme.title,
                subtitle: "\(ranked.count) popular nearby",
                symbol: theme.symbol,
                places: ranked
            )
        }
    }

    func photoURL(for place: DetailedPlace, maxWidthPx: Int = 600) -> URL? {
        // The cover photo through the shared cached endpoint (`PlacePhoto`); an Apple result is
        // matched to its Google place first, so it gets a photo before it's tapped too.
        PlacePhoto.url(for: place, maxWidthPx: maxWidthPx)
    }
}

private extension CLLocationCoordinate2D {
    func distance(to other: CLLocationCoordinate2D) -> CLLocationDistance {
        CLLocation(latitude: latitude, longitude: longitude)
            .distance(from: CLLocation(latitude: other.latitude, longitude: other.longitude))
    }
}
