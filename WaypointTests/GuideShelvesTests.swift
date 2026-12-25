import CoreLocation
import XCTest
@testable import Waypoint

/// The Guides and City Guides shelves are assembled from nearby searches. These answer the
/// searches from a stub, so what's checked is the assembly: which collections are made, from
/// what, and what's dropped.
@MainActor
final class GuideShelvesTests: XCTestCase {
    private let midtown = CLLocationCoordinate2D(latitude: 40.7484, longitude: -73.9967)

    func testEveryThemeWithEnoughPhotographedPlacesBecomesAGuide() async {
        let guides = GuidesViewModel(service: StubNearby { types, coordinate in
            // Parks come back with only two places: below three it's a search result, not a guide.
            let count = types.contains("park") ? 2 : 4
            return (1...count).map { StubNearby.place("\(types[0])-\($0)", at: coordinate) }
        })

        await guides.loadIfNeeded(around: midtown)

        XCTAssertEqual(guides.guides.map(\.id), ["coffee", "dinner", "nightlife", "culture"])
        XCTAssertEqual(guides.guides.first?.subtitle, "4 popular nearby")
        XCTAssertEqual(guides.guides.first?.places.count, 4)
    }

    func testPlacesWithoutAPhotoAreLeftOutOfAGuide() async {
        let guides = GuidesViewModel(service: StubNearby { _, coordinate in
            [StubNearby.place("a", at: coordinate), StubNearby.place("b", at: coordinate),
             StubNearby.place("c", at: coordinate, photographed: false)]
        })

        await guides.loadIfNeeded(around: midtown)

        XCTAssertTrue(guides.guides.isEmpty, "Two photographed places aren't enough for a guide")
    }

    /// Panned from one city to the next before the first answered: its guides land last and are
    /// dropped, and a second ask for the city on its way doesn't search again.
    func testASlowCitysGuidesDontReplaceTheOneBeingLookedAt() async throws {
        let boston = CLLocationCoordinate2D(latitude: 42.3601, longitude: -71.0589)
        let service = HeldNearby()
        let guides = GuidesViewModel(service: service)
        let first = Task { await guides.loadIfNeeded(around: midtown) }
        try await waitForFive(service, at: midtown)
        let second = Task { await guides.loadIfNeeded(around: boston) }
        try await waitForFive(service, at: boston)

        // On its own: were it to search again, waiting for it here would wait for ever.
        let again = Task { await guides.loadIfNeeded(around: boston) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(service.held(at: boston), 5, "already on its way")

        service.answer(at: boston)
        await second.value
        await again.value
        XCTAssertFalse(guides.isLoading)
        service.answer(at: midtown)
        await first.value
        XCTAssertEqual(guides.guides.count, 5)
        XCTAssertEqual(guides.guides.first?.places.first?.location?.latitude, boston.latitude)

        // The city shown is the one it knows it has: New York is asked for again.
        let back = Task { await guides.loadIfNeeded(around: midtown) }
        try await waitForFive(service, at: midtown)
        service.answer(at: midtown)
        await back.value
        XCTAssertEqual(guides.guides.first?.places.first?.location?.latitude, midtown.latitude)
    }

    private func waitForFive(_ service: HeldNearby, at place: CLLocationCoordinate2D) async throws {
        let deadline = Date().addingTimeInterval(5)
        while service.held(at: place) < 5, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        guard service.held(at: place) == 5 else {
            service.answer(at: midtown)
            service.answer(at: place)
            throw XCTestError(.timeoutWhileWaiting)
        }
    }

    func testCancelledCityLoadDoesNotPublishOrPreventRetry() async {
        let cities = CityGuidesViewModel(service: StubNearby { _, coordinate in
            (1...3).map { StubNearby.place("p\($0)", at: coordinate) }
        })
        let load = Task { await cities.loadIfNeeded(around: midtown) }
        load.cancel()
        await load.value
        XCTAssertTrue(cities.cityGuides.isEmpty)
        XCTAssertFalse(cities.isLoading)
        await cities.loadIfNeeded(around: midtown)
        XCTAssertEqual(cities.cityGuides.count, 6)
    }

    func testCityGuidesSkipTheCityYouAreInAndListTheNearestOthers() async {
        let cities = CityGuidesViewModel(service: StubNearby { _, coordinate in
            (1...3).map { StubNearby.place("p\($0)", at: coordinate) }
        })

        await cities.loadIfNeeded(around: midtown)

        XCTAssertEqual(cities.cityGuides.count, 6)
        XCTAssertFalse(cities.cityGuides.contains { $0.name == "New York" }, "No guide to the city you're standing in")
        XCTAssertEqual(cities.cityGuides.first?.name, "Philadelphia")
    }

    #if DEBUG
    /// The UI tests' fixture (`-WaypointDebugGuidesFixture`) fills every shelf, and its places
    /// never ask for a photo: their ids are too short to be Google place ids.
    func testTheDebugFixtureFillsBothShelvesWithoutPhotoRequests() async throws {
        let guides = GuidesViewModel(service: DebugNearbyFixture())
        let cities = CityGuidesViewModel(service: DebugNearbyFixture())

        await guides.loadIfNeeded(around: midtown)
        await cities.loadIfNeeded(around: midtown)

        XCTAssertEqual(guides.guides.count, 5)
        XCTAssertEqual(cities.cityGuides.count, 6)
        let place = try XCTUnwrap(guides.guides.first?.places.first)
        XCTAssertNil(PlacePhoto.url(for: place, maxWidthPx: 600))
    }
    #endif
}

/// Holds every search until the test answers for its city.
private final class HeldNearby: NearbyPlaceSearching, @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [(latitude: Double, resume: CheckedContinuation<Void, Never>)] = []

    func held(at city: CLLocationCoordinate2D) -> Int { lock.withLock { waiting.count { $0.latitude == city.latitude } } }

    func answer(at city: CLLocationCoordinate2D) {
        let ready = lock.withLock {
            defer { waiting.removeAll { $0.latitude == city.latitude } }
            return waiting.filter { $0.latitude == city.latitude }
        }
        ready.forEach { $0.resume.resume() }
    }

    func searchNearby(includedTypes: [String], coordinate: CLLocationCoordinate2D, radius: Double,
                      maxResults: Int, primaryTypesOnly: Bool, longLived: Bool) async throws -> [DetailedPlace] {
        await withCheckedContinuation { resume in lock.withLock { waiting.append((coordinate.latitude, resume)) } }
        return (1...3).map { StubNearby.place("\(includedTypes[0])-\($0)", at: coordinate) }
    }
}

/// Answers nearby searches from a closure.
private struct StubNearby: NearbyPlaceSearching {
    let answer: @Sendable ([String], CLLocationCoordinate2D) -> [DetailedPlace]

    init(_ answer: @escaping @Sendable ([String], CLLocationCoordinate2D) -> [DetailedPlace]) {
        self.answer = answer
    }

    func searchNearby(includedTypes: [String], coordinate: CLLocationCoordinate2D, radius: Double,
                      maxResults: Int, primaryTypesOnly: Bool, longLived: Bool) async throws -> [DetailedPlace] {
        answer(includedTypes, coordinate)
    }

    static func place(_ name: String, at coordinate: CLLocationCoordinate2D, photographed: Bool = true) -> DetailedPlace {
        DetailedPlace(
            id: "stub-\(name)", displayName: .init(text: name, languageCode: "en"),
            primaryTypeDisplayName: nil, formattedAddress: nil, internationalPhoneNumber: nil,
            websiteUri: nil, rating: nil, userRatingCount: nil, businessStatus: nil,
            currentOpeningHours: nil,
            location: .init(latitude: coordinate.latitude, longitude: coordinate.longitude),
            photos: photographed ? [.init(name: "photo", widthPx: nil, heightPx: nil, authorAttributions: nil)] : nil,
            reviews: nil, editorialSummary: nil, priceLevel: nil, priceRange: nil, googleMapsUri: nil,
            paymentOptions: nil, goodForChildren: nil, restroom: nil, outdoorSeating: nil,
            servesVegetarianFood: nil, takeout: nil, delivery: nil, dineIn: nil
        )
    }
}
