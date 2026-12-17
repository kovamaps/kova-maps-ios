import CoreLocation
import Foundation

/// A nearby search by place type: what the Guides and City Guides shelves are assembled from.
/// Google answers it in the app. UI tests can't use Google (`GoogleCallGate` refuses every call
/// in a test run), so a debug fixture answers it there instead (`DebugNearbyFixture`), and the
/// shelves' own assembly (themes, the three-place minimum, which cities) still runs as it does
/// for real. `GooglePlacesService` conforms in its own file (Sendable conformance must sit there).
protocol NearbyPlaceSearching: Sendable {
    func searchNearby(
        includedTypes: [String],
        coordinate: CLLocationCoordinate2D,
        radius: Double,
        maxResults: Int,
        primaryTypesOnly: Bool,
        longLived: Bool
    ) async throws -> [DetailedPlace]
}

enum NearbyPlaceSource {
    /// What the guide shelves search with: Google, or the fixture when a debug build is launched
    /// with `-WaypointDebugGuidesFixture YES`.
    static var forGuides: any NearbyPlaceSearching {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: DebugNearbyFixture.argument) { return DebugNearbyFixture() }
        #endif
        return GooglePlacesService()
    }
}

#if DEBUG
/// `-WaypointDebugGuidesFixture YES`: answers the guide shelves' nearby searches with five made-up
/// places per search, laid around the searched point, so UI tests can open a guide without
/// Google. Each place has a photo entry, which the shelves require of a cover; the ids are too
/// short to be Google place ids, so no photo is ever fetched for them (`PlacePhoto.url`).
struct DebugNearbyFixture: NearbyPlaceSearching {
    static let argument = "WaypointDebugGuidesFixture"
    static let placesPerSearch = 5

    func searchNearby(
        includedTypes: [String],
        coordinate: CLLocationCoordinate2D,
        radius: Double,
        maxResults: Int,
        primaryTypesOnly: Bool,
        longLived: Bool
    ) async throws -> [DetailedPlace] {
        guard maxResults > 0 else { return [] }
        let type = includedTypes.first ?? "place"
        let typeName = type.replacingOccurrences(of: "_", with: " ").capitalized
        return (1...min(Self.placesPerSearch, maxResults)).map { index in
            DetailedPlace(
                id: "dbg-\(type.prefix(3))\(index)",
                displayName: .init(text: "Fixture \(typeName) \(index)", languageCode: "en"),
                primaryTypeDisplayName: .init(text: typeName, languageCode: "en"),
                primaryType: type,
                formattedAddress: nil,
                internationalPhoneNumber: nil,
                websiteUri: nil,
                rating: nil,
                userRatingCount: nil,
                businessStatus: nil,
                currentOpeningHours: nil,
                location: .init(latitude: coordinate.latitude + Double(index) * 0.001,
                                longitude: coordinate.longitude),
                photos: [.init(name: "fixture", widthPx: nil, heightPx: nil, authorAttributions: nil)],
                reviews: nil,
                editorialSummary: nil,
                priceLevel: nil,
                priceRange: nil,
                googleMapsUri: nil,
                paymentOptions: nil,
                goodForChildren: nil,
                restroom: nil,
                outdoorSeating: nil,
                servesVegetarianFood: nil,
                takeout: nil,
                delivery: nil,
                dineIn: nil
            )
        }
    }
}
#endif
