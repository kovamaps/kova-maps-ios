import CoreLocation
import XCTest
@testable import Waypoint

/// A venue with no floor plan names its places straight on the map.
@MainActor
final class VenuePlacesTests: XCTestCase {
    private func poi(_ name: String, _ category: IndoorPOI.Category, lat: Double = 28.4734, lon: Double = -81.4666) -> IndoorPOI {
        IndoorPOI(id: name, name: name, category: category, level: nil,
                  coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon))
    }

    func testRidesAndShowsAreAttractions() {
        typealias P = IndoorPOI
        XCTAssertEqual(P.category(appleRawCategory: "MKPOICategoryAmusementPark", name: "Hollywood Rip Ride Rockit"), .attraction)
        XCTAssertEqual(P.category(appleRawCategory: "MKPOICategoryMovieTheater", name: "Universal Cinemark"), .attraction)
        XCTAssertEqual(P.category(appleRawCategory: "MKPOICategoryMiniGolf", name: "Hollywood Drive-In Golf"), .attraction)
        XCTAssertEqual(P.category(appleRawCategory: "MKPOICategoryRestaurant", name: "Antojitos"), .food)
        XCTAssertEqual(P.category(appleRawCategory: "MKPOICategoryStore", name: "Universal Studios Store"), .shop)
        XCTAssertTrue(poi("Blue Man Group", .attraction).isProminent)
        XCTAssertEqual(P.Category.attraction.title, "Rides & Attractions")
    }

    func testNamesWhatPeopleComeForAndHoldsServicesUntilClose() {
        let places = [
            poi("Antojitos", .food, lat: 28.4734), poi("Rip Ride Rockit", .attraction, lat: 28.4744),
            poi("Universal Store", .shop, lat: 28.4754), poi("ATM", .service, lat: 28.4764),
            poi("Restroom", .restroom, lat: 28.4774),
        ]
        // The layers hold services back by zoom tier: what people come for from 15.5, restrooms
        // from 17, services from 18.2 (`IndoorPlanLayers.Tier`).
        let tiers = Dictionary(uniqueKeysWithValues: places.map { ($0.name, IndoorPlanLayers.Tier.of($0)) })
        XCTAssertEqual(Set(tiers.filter { $0.value == .wanted }.keys), ["Antojitos", "Rip Ride Rockit", "Universal Store"])
        XCTAssertEqual(tiers["Restroom"], .amenities)
        XCTAssertEqual(tiers["ATM"], .services)
        let content = IndoorPlanLayers.content(features: [], pois: places, isAirport: false, isDark: false,
                                               key: "v", prefix: "kova-venue", everyFloor: true)
        XCTAssertEqual(content.places.count, 5, "every place is in the layers; zoom decides which show")
    }

    func testSearchesTheVenueItselfBetweenAPlazaAndAPark() {
        func halfSide(_ radius: Double) -> Double {
            let venue = KnownVenue(name: "V", shortName: "V", center: CLLocationCoordinate2D(latitude: 28, longitude: -81),
                                   radius: radius, kind: .other)
            let area = IndoorViewModel.venueSearchArea(for: venue)
            XCTAssertEqual(area.center.latitude, 28)
            let lats = area.boundary.map(\.latitude)
            return (lats.max()! - lats.min()!) / 2 * 111_320
        }
        XCTAssertEqual(halfSide(291), 291, accuracy: 1)     // CityWalk: its own size
        XCTAssertEqual(halfSide(60), 150, accuracy: 1)      // never smaller than a plaza
        XCTAssertEqual(halfSide(2_500), 800, accuracy: 1)   // never the whole airfield
    }

    /// Outside any venue: storefronts are fetched a square at a time, only at street zoom.
    func testStreetPlacesLoadAtStreetZoomOnlyAndClearWhenLeaving() async throws {
        actor Calls { var count = 0; func add() { count += 1 } }
        let calls = Calls()
        let model = StreetPlacesViewModel(search: { center, _ in
            await calls.add()
            return [IndoorPOI(id: "p\(center.latitude),\(center.longitude)", name: "Cafe", category: .food, level: nil, coordinate: center)]
        })
        let here = CLLocationCoordinate2D(latitude: 28.5383, longitude: -81.3792)
        model.cameraChanged(center: here, distance: 2_000, enabled: true)     // too far out
        model.cameraChanged(center: here, distance: 300, enabled: false)      // in a venue, on a trip
        try await Task.sleep(for: .milliseconds(80))
        var count = await calls.count
        XCTAssertEqual(count, 0)
        XCTAssertTrue(model.places.isEmpty)

        model.cameraChanged(center: here, distance: 300, enabled: true)
        try await Task.sleep(for: .milliseconds(150))
        count = await calls.count
        XCTAssertEqual(count, 1)                                              // the square under the map
        XCTAssertEqual(model.places.count, 1)
        // The allowance: a second search inside the gap is not sent.
        model.cameraChanged(center: here, distance: 300, enabled: true)
        try await Task.sleep(for: .milliseconds(80))
        count = await calls.count
        XCTAssertEqual(count, 1)
        // A map left standing still goes on to its neighbours once the gap has passed.
        let deadline = Date().addingTimeInterval(StreetPlacesViewModel.offScreenGap + 2)
        while await calls.count < 2, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        count = await calls.count
        XCTAssertGreaterThanOrEqual(count, 2)

        model.cameraChanged(center: here, distance: 5_000, enabled: true)
        XCTAssertTrue(model.places.isEmpty)
    }

    /// Waits for the street search's places without a fixed sleep, which a busy machine outruns.
    private func waitForPlaces(_ model: StreetPlacesViewModel, count: Int) async throws {
        let deadline = Date().addingTimeInterval(3)
        while model.places.count < count, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.places.count, count)
    }

    private func streetModel(fillInsPlacedFirst: Bool = false) -> StreetPlacesViewModel {
        StreetPlacesViewModel(search: { center, _ in
            [IndoorPOI(id: "cafe", name: "Devoción", category: .food, level: nil, coordinate: center,
                       hint: "MKPOICategoryCafe"),
             IndoorPOI(id: "bank", name: "Chase", category: .service, level: nil,
                       coordinate: CLLocationCoordinate2D(latitude: center.latitude + 0.0003, longitude: center.longitude),
                       hint: "MKPOICategoryBank"),
             IndoorPOI(id: "stop", name: "Bedford Av", category: .transit, level: nil, coordinate: center,
                       hint: "MKPOICategoryPublicTransport")]
        }, fillInsPlacedFirst: fillInsPlacedFirst)
    }

    /// The map around `center`, read from `distance` metres up under `style`.
    private func area(around center: CLLocationCoordinate2D, distance: Double = 300, span: Double = 0.004,
                      bearing: Double = 0, pitch: Double = 0, zoom: Double = 17,
                      style: String = "explore") -> StreetPlaceStyle.Coverage {
        let corners = [(span, -span), (span, span), (-span, span), (-span, -span)].map {
            CLLocationCoordinate2D(latitude: center.latitude + $0.0, longitude: center.longitude + $0.1)
        }
        return StreetPlaceStyle.Coverage(corners: corners, distance: distance, bearing: bearing, pitch: pitch, zoom: zoom,
                                         style: style)
    }

    private let here = CLLocationCoordinate2D(latitude: 40.7192, longitude: -73.9566)
    /// A kilometre north: none of the test's places are there.
    private var away: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: here.latitude + 0.01, longitude: here.longitude) }

    private func loadedStreetModel(_ model: StreetPlacesViewModel? = nil) async throws -> StreetPlacesViewModel {
        let model = model ?? streetModel()
        model.cameraChanged(center: here, distance: 300, enabled: true)
        try await waitForPlaces(model, count: 3)
        return model
    }

    /// What's drawn is the search less what the base map names, and only where the map was read.
    func testStreetFillInsLeaveOutWhatTheBaseMapNames() async throws {
        let model = try await loadedStreetModel()
        XCTAssertTrue(model.fillIns.isEmpty)                                     // map not read yet

        model.baseMapPlacesChanged([], over: area(around: here))
        XCTAssertEqual(Set(model.fillIns.map(\.id)), ["cafe", "bank"])           // no transit stop

        let cafe = try XCTUnwrap(model.places.first { $0.id == "cafe" })
        model.baseMapPlacesChanged([StreetPlaceStyle.BaseLabel(name: "Devocion", coordinate: cafe.coordinate)], over: area(around: here))
        XCTAssertEqual(model.fillIns.map(\.id), ["bank"])                        // Mapbox names the cafe

        model.cameraChanged(center: here, distance: 5_000, enabled: true)
        XCTAssertTrue(model.fillIns.isEmpty)
    }

    /// What Standard draws on ground just read is what counts there: a label it has since dropped
    /// no longer names its shop, and coming back gives what a fresh launch would.
    func testTheLatestReadOfTheGroundIsWhatCounts() async throws {
        let model = try await loadedStreetModel()
        let cafe = try XCTUnwrap(model.places.first { $0.id == "cafe" })
        model.baseMapPlacesChanged([StreetPlaceStyle.BaseLabel(name: "Devoción", coordinate: cafe.coordinate)], over: area(around: here))
        XCTAssertEqual(model.fillIns.map(\.id), ["bank"])
        model.baseMapPlacesChanged([], over: area(around: here, span: 0.003))
        XCTAssertEqual(Set(model.fillIns.map(\.id)), ["cafe", "bank"])

        let fresh = try await loadedStreetModel()
        fresh.baseMapPlacesChanged([], over: area(around: here, span: 0.003))
        XCTAssertEqual(Set(fresh.fillIns.map(\.id)), Set(model.fillIns.map(\.id)))
    }

    /// A label read just off the latest ground still names its shop while the map is drawn the
    /// same way.
    func testALabelJustOffTheReadGroundStillCounts() async throws {
        let model = try await loadedStreetModel()
        let cafe = try XCTUnwrap(model.places.first { $0.id == "cafe" })
        let label = CLLocationCoordinate2D(latitude: cafe.coordinate.latitude - 0.0004, longitude: cafe.coordinate.longitude)
        model.baseMapPlacesChanged([StreetPlaceStyle.BaseLabel(name: "Devoción", coordinate: label)], over: area(around: here))
        model.baseMapPlacesChanged([], over: area(around: cafe.coordinate, span: 0.00035))
        XCTAssertEqual(model.fillIns.map(\.id), ["bank"])
    }

    /// Ground not yet read (a pan's new strip) gets no fill-ins until the map settles over it.
    func testPlacesOutsideTheReadMapWaitForIt() async throws {
        let model = try await loadedStreetModel()
        model.baseMapPlacesChanged([], over: area(around: away, span: 0.001))
        XCTAssertTrue(model.fillIns.isEmpty)
        model.baseMapPlacesChanged([], over: area(around: here))
        XCTAssertEqual(Set(model.fillIns.map(\.id)), ["cafe", "bank"])
    }

    /// Map read from further out doesn't vouch for a closer view: Standard names more there.
    func testZoomingInWaitsForTheCloserRead() async throws {
        let model = try await loadedStreetModel()
        model.baseMapPlacesChanged([], over: area(around: here, distance: 400))
        XCTAssertEqual(model.fillIns.count, 2)
        // Zoomed in a full level over ground away from them: the read from 400 m no longer counts.
        model.baseMapPlacesChanged([], over: area(around: away, distance: 200, span: 0.0005))
        XCTAssertTrue(model.fillIns.isEmpty)
    }

    /// Zoomed out from a view where Standard named the cafe, to one where it doesn't: the same
    /// shops as opening straight on the wider view.
    func testTheSameViewSettlesTheSameWayHoweverItWasReached() async throws {
        let direct = try await loadedStreetModel()
        direct.baseMapPlacesChanged([], over: area(around: here, distance: 300))

        let zoomedOut = try await loadedStreetModel()
        let cafe = try XCTUnwrap(zoomedOut.places.first { $0.id == "cafe" })
        zoomedOut.baseMapPlacesChanged([StreetPlaceStyle.BaseLabel(name: "Devoción", coordinate: cafe.coordinate)], over: area(around: here, distance: 200))
        XCTAssertEqual(zoomedOut.fillIns.map(\.id), ["bank"])
        zoomedOut.baseMapPlacesChanged([], over: area(around: here, distance: 300))

        XCTAssertEqual(Set(zoomedOut.fillIns.map(\.id)), Set(direct.fillIns.map(\.id)))
        XCTAssertEqual(Set(direct.fillIns.map(\.id)), ["cafe", "bank"])
    }

    /// Turned well round, Standard lays its labels out afresh: a label read before the turn, just
    /// off the ground read after it, no longer counts.
    func testTurningTheMapReadsItsLabelsAfresh() async throws {
        let model = try await loadedStreetModel()
        let cafe = try XCTUnwrap(model.places.first { $0.id == "cafe" })
        let label = CLLocationCoordinate2D(latitude: cafe.coordinate.latitude - 0.0004, longitude: cafe.coordinate.longitude)
        model.baseMapPlacesChanged([StreetPlaceStyle.BaseLabel(name: "Devoción", coordinate: label)], over: area(around: here))
        model.baseMapPlacesChanged([], over: area(around: cafe.coordinate, span: 0.00035, bearing: 10))
        XCTAssertEqual(model.fillIns.map(\.id), ["bank"])                       // a nudge: still named
        model.baseMapPlacesChanged([], over: area(around: cafe.coordinate, span: 0.00035, bearing: 90))
        XCTAssertEqual(Set(model.fillIns.map(\.id)), ["cafe", "bank"])           // turned: Apple's
    }

    /// What Explore's labels named says nothing about another style's.
    func testAnotherModesLabelsStartAfresh() async throws {
        let model = try await loadedStreetModel()
        let cafe = try XCTUnwrap(model.places.first { $0.id == "cafe" })
        let label = CLLocationCoordinate2D(latitude: cafe.coordinate.latitude - 0.0004, longitude: cafe.coordinate.longitude)
        model.baseMapPlacesChanged([StreetPlaceStyle.BaseLabel(name: "Devoción", coordinate: label)], over: area(around: here))
        XCTAssertEqual(model.fillIns.map(\.id), ["bank"])
        model.baseMapPlacesChanged([], over: area(around: cafe.coordinate, span: 0.00035, style: "flat"))
        XCTAssertEqual(Set(model.fillIns.map(\.id)), ["cafe", "bank"])
    }

    /// The layer is drawn only within a quarter zoom level of the latest read.
    func testTheFillInsKeepToTheZoomTheyWereChosenFor() async throws {
        let model = try await loadedStreetModel()
        model.baseMapPlacesChanged([], over: StreetPlaceStyle.Coverage(corners: [], distance: 300, zoom: 17.6, style: "explore"))
        // Zooming out keeps them a while; zooming in hides them sooner.
        XCTAssertEqual(model.zoomBand.lowerBound, 16.6, accuracy: 1e-9)
        XCTAssertEqual(model.zoomBand.upperBound, 17.85, accuracy: 1e-9)
    }

    /// A shop on the edge of the searched squares meets the label just across the edge.
    func testALabelJustPastTheSearchedSquaresStillCounts() async throws {
        let model = StreetPlacesViewModel(search: { center, _ in
            // The block reaches 1.5 squares (0.0045°) north of its middle square's centre.
            [IndoorPOI(id: "edge", name: "Northside Bakery", category: .food, level: nil,
                       coordinate: CLLocationCoordinate2D(latitude: center.latitude + 0.0044, longitude: center.longitude),
                       hint: "MKPOICategoryBakery")]
        })
        model.cameraChanged(center: here, distance: 300, enabled: true)
        try await waitForPlaces(model, count: 1)
        let shop = try XCTUnwrap(model.places.first)
        let label = CLLocationCoordinate2D(latitude: shop.coordinate.latitude + 0.0004, longitude: shop.coordinate.longitude)
        model.baseMapPlacesChanged([StreetPlaceStyle.BaseLabel(name: "Northside Bakery", coordinate: label)], over: area(around: shop.coordinate))
        XCTAssertTrue(model.fillIns.isEmpty)
    }

    /// The layer is built once per set of fill-ins and light, however often the screen asks.
    func testTheFillInLayerIsBuiltOnlyWhenItChanges() async throws {
        let model = try await loadedStreetModel()
        model.baseMapPlacesChanged([], over: area(around: here))
        _ = model.layerContent(dark: true)
        _ = model.layerContent(dark: true)
        XCTAssertEqual(model.layerBuilds, 1)
        XCTAssertEqual(model.layerContent(dark: true).features.count, 2)
        _ = model.layerContent(dark: false)
        XCTAssertEqual(model.layerBuilds, 2)
        let cafe = try XCTUnwrap(model.places.first { $0.id == "cafe" })
        model.baseMapPlacesChanged([StreetPlaceStyle.BaseLabel(name: "Devoción", coordinate: cafe.coordinate)], over: area(around: here))
        XCTAssertEqual(model.layerContent(dark: false).features.count, 1)
        XCTAssertEqual(model.layerBuilds, 3)
    }

    /// A forgotten square takes the reads over it with it, so coming back re-reads first.
    func testAReadOverAForgottenSquareIsForgottenWithIt() {
        let cell = StreetPlacesViewModel.Cell(here)
        XCTAssertTrue(StreetPlacesViewModel.overlaps(area(around: cell.center, span: 0.001), cell))   // inside it
        XCTAssertTrue(StreetPlacesViewModel.overlaps(area(around: cell.center, span: 0.01), cell))    // all round it
        let edge = CLLocationCoordinate2D(latitude: cell.center.latitude + 0.0017, longitude: cell.center.longitude)
        XCTAssertTrue(StreetPlacesViewModel.overlaps(area(around: edge, span: 0.0005), cell))        // across its edge
        XCTAssertFalse(StreetPlacesViewModel.overlaps(area(around: away, span: 0.001), cell))
        // A read just past the square (35 m off its north edge) could have leant on a label in
        // it, 50 m being the match distance.
        let past = CLLocationCoordinate2D(latitude: cell.center.latitude + 0.0015 + 0.0007, longitude: cell.center.longitude)
        XCTAssertTrue(StreetPlacesViewModel.overlaps(area(around: past, span: 0.0004), cell))
    }

    /// A tilted view's far labels fill many unsearched squares; pruning them keeps the read.
    func testPruningFarLabelsKeepsTheReadOverThePlaces() async throws {
        let model = try await loadedStreetModel()
        let far = (0..<60).map { i in
            StreetPlaceStyle.BaseLabel(name: "Far \(i)", coordinate: CLLocationCoordinate2D(latitude: here.latitude + 0.02 + Double(i) * 0.003,
                                                                  longitude: here.longitude))
        }
        model.baseMapPlacesChanged(far, over: area(around: here))
        model.baseMapPlacesChanged(far, over: area(around: here, span: 0.0035))
        XCTAssertEqual(Set(model.fillIns.map(\.id)), ["cafe", "bank"])
    }

    /// A failed search is tried again rather than taken for an empty street.
    func testAFailedSearchIsTriedAgain() async throws {
        let calls = CallCounter()
        // The first search (the square under the map) fails; the rest answer.
        let model = StreetPlacesViewModel(search: { center, _ in
            guard await calls.next() > 1 else { return nil }
            return [IndoorPOI(id: "cafe \(center.latitude) \(center.longitude)", name: "Devoción", category: .food,
                              level: nil, coordinate: center, hint: "MKPOICategoryCafe")]
        })
        let middle = StreetPlacesViewModel.Cell(here).center
        let wanted = "cafe \(middle.latitude) \(middle.longitude)"
        model.cameraChanged(center: here, distance: 300, enabled: true)
        let deadline = Date().addingTimeInterval(12)
        while !model.places.contains(where: { $0.id == wanted }), Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(model.places.contains { $0.id == wanted })
    }

    /// The square under the map first, then its quarters if it came back full, then the rest;
    /// a failed search waits its turn.
    func testSearchOrderPutsTheGroundOnScreenFirst() {
        let cell = StreetPlacesViewModel.Cell(here)
        let now = Date()
        var next = StreetPlacesViewModel.nextJob(around: cell, done: { _ in false }, quarters: { _ in [] },
                                                 retryAt: { _ in nil }, now: now)
        XCTAssertEqual(next.job, .init(cell: cell, quarter: nil))
        next = StreetPlacesViewModel.nextJob(around: cell, done: { $0 == cell }, quarters: { $0 == cell ? [2, 0] : [] },
                                             retryAt: { _ in nil }, now: now)
        XCTAssertEqual(next.job, .init(cell: cell, quarter: 0))
        let later = now.addingTimeInterval(30)
        next = StreetPlacesViewModel.nextJob(around: cell, done: { $0 == cell }, quarters: { $0 == cell ? [0] : [] },
                                             retryAt: { $0.cell == cell ? later : nil }, now: now)
        XCTAssertEqual(next.job?.cell == cell, false)                  // the failed quarter waits
        XCTAssertEqual(next.soonest, later)
        // A full square off screen gets no quarter searches; one on screen does.
        let east = StreetPlacesViewModel.Cell(row: cell.row, column: cell.column + 1)
        let off = StreetPlacesViewModel.nextJob(around: cell, done: { _ in true }, quarters: { $0 == east ? [0, 1, 2, 3] : [] },
                                                onScreen: { _ in false }, retryAt: { _ in nil }, now: now)
        XCTAssertNil(off.job)
        let on = StreetPlacesViewModel.nextJob(around: cell, done: { _ in true }, quarters: { $0 == east ? [0, 1, 2, 3] : [] },
                                               onScreen: { $0 == east }, retryAt: { _ in nil }, now: now)
        XCTAssertEqual(on.job, .init(cell: east, quarter: 0))
    }

    /// A long backoff left behind on one street doesn't hold up the searches on the next.
    func testALongRetryDoesNotStallTheNextStreet() async throws {
        let failing = StreetPlacesViewModel.Cell(here).center
        let times = SearchLog()
        let model = StreetPlacesViewModel(search: { center, _ in
            await times.note(center)
            if abs(center.latitude - failing.latitude) < 1e-9, abs(center.longitude - failing.longitude) < 1e-9 { return nil }
            return []
        }, gaps: (0.02, 0.02))
        model.cameraChanged(center: here, distance: 300, enabled: true)
        // All nine squares tried, one failed: the next try of that one is 5 s off.
        let deadline = Date().addingTimeInterval(3)
        while await times.count < 9, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let tried = await times.count
        XCTAssertEqual(tried, 9)
        // Over to a street 3 km away: its nine go at the normal pace, not after the 5 s wait.
        let there = CLLocationCoordinate2D(latitude: here.latitude + 0.03, longitude: here.longitude)
        model.cameraChanged(center: there, distance: 300, enabled: true)
        let soon = Date().addingTimeInterval(2)
        while await times.count < 18, Date() < soon { try await Task.sleep(for: .milliseconds(20)) }
        let triedThere = await times.count
        XCTAssertEqual(triedThere, 18)
    }

    /// A full square next door gets its quarter searches once the map settles with it on screen,
    /// without waiting for another camera move.
    func testAFullNeighbourComingIntoViewIsSearchedCloser() async throws {
        let cell = StreetPlacesViewModel.Cell(here)
        let east = StreetPlacesViewModel.Cell(row: cell.row, column: cell.column + 1)
        let radii = RadiusLog()
        let model = StreetPlacesViewModel(search: { center, radius in
            await radii.note(radius)
            guard StreetPlacesViewModel.Cell(center) == east, radius == StreetPlacesViewModel.searchRadius else { return [] }
            return (0..<StreetPlacesViewModel.saturation).map { i in
                IndoorPOI(id: "east \(i)", name: "Shop \(i)", category: .shop, level: nil,
                          coordinate: CLLocationCoordinate2D(latitude: center.latitude + Double(i) * 0.00002, longitude: center.longitude),
                          hint: "MKPOICategoryStore")
            }
        }, gaps: (0.02, 0.02))
        model.cameraChanged(center: here, distance: 300, enabled: true)
        var deadline = Date().addingTimeInterval(3)
        while await radii.count < 9, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(200))
        let wholeOnly = await radii.count
        XCTAssertEqual(wholeOnly, 9)                                            // east is off screen: no quarters yet
        model.baseMapPlacesChanged([], over: area(around: east.center, span: 0.001))
        deadline = Date().addingTimeInterval(2)
        while await radii.count < 13, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let quarters = await radii.small
        XCTAssertEqual(quarters, 4)
    }

    /// No more street searches than the budget allows in any window, however much is waiting.
    func testStreetSearchesKeepToTheirBudget() async throws {
        let times = SearchLog()
        let model = StreetPlacesViewModel(search: { center, _ in
            await times.note(center)
            return []
        }, gaps: (0.01, 0.01), budget: (3, 1))
        model.cameraChanged(center: here, distance: 300, enabled: true)
        try await Task.sleep(for: .milliseconds(500))
        let early = await times.count
        XCTAssertEqual(early, 3)
        let deadline = Date().addingTimeInterval(2)
        while await times.count < 4, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let stamps = await times.stamps
        XCTAssertGreaterThanOrEqual(stamps.count, 4)
        XCTAssertGreaterThanOrEqual(stamps[3].timeIntervalSince(stamps[0]), 0.95)
    }

    /// A label Standard drops anywhere the labels were read (the margins too, not only the ground
    /// that vouches for fill-ins) no longer names its shop.
    func testALabelDroppedInTheMarginIsRetired() async throws {
        let model = try await loadedStreetModel()
        let cafe = try XCTUnwrap(model.places.first { $0.id == "cafe" })
        let label = CLLocationCoordinate2D(latitude: cafe.coordinate.latitude - 0.0004, longitude: cafe.coordinate.longitude)
        model.baseMapPlacesChanged([StreetPlaceStyle.BaseLabel(name: "Devoción", coordinate: label)], over: area(around: here))
        XCTAssertEqual(model.fillIns.map(\.id), ["bank"])
        // Held ground round the cafe only; the label's spot read but in the margin.
        let held = area(around: cafe.coordinate, span: 0.00035)
        let viewed = area(around: cafe.coordinate, span: 0.001)
        let read = StreetPlaceStyle.Coverage(
            corners: held.corners.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) },
            viewed: viewed.corners.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) },
            distance: 300, style: "explore")
        model.baseMapPlacesChanged([], over: read)
        XCTAssertEqual(Set(model.fillIns.map(\.id)), ["cafe", "bank"])
    }

    /// A search waiting for its turn holds nothing up: squares on disk behind it draw at once,
    /// here and after a move.
    func testSquaresOnDiskDoNotWaitBehindASearch() async throws {
        let cache = DiskCache<[StreetPlacesViewModel.SavedPlace]>(name: "street-places-test-\(UUID().uuidString)", ttl: 3600)
        let cell = StreetPlacesViewModel.Cell(here)
        let corner = StreetPlacesViewModel.Cell(row: cell.row + 1, column: cell.column + 1)     // last in the queue
        let elsewhere = StreetPlacesViewModel.Cell(CLLocationCoordinate2D(latitude: here.latitude + 0.03, longitude: here.longitude))
        func saved(_ id: String, _ at: StreetPlacesViewModel.Cell) -> [StreetPlacesViewModel.SavedPlace] {
            [StreetPlacesViewModel.SavedPlace(IndoorPOI(id: id, name: id, category: .food, level: nil, coordinate: at.center,
                                                        hint: "MKPOICategoryCafe"))]
        }
        await cache.store(saved("on disk", corner), forKey: "\(corner.row),\(corner.column)")
        await cache.store(saved("on disk there", elsewhere), forKey: "\(elsewhere.row),\(elsewhere.column)")
        let model = StreetPlacesViewModel(search: { _, _ in [] }, cache: cache, gaps: (0.01, 0.01), budget: (1, 5))
        model.cameraChanged(center: here, distance: 300, enabled: true)
        var deadline = Date().addingTimeInterval(1)
        while !model.places.contains(where: { $0.id == "on disk" }), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(model.places.contains { $0.id == "on disk" })               // not after the 5 s window
        model.cameraChanged(center: elsewhere.center, distance: 300, enabled: true)
        deadline = Date().addingTimeInterval(1)
        while !model.places.contains(where: { $0.id == "on disk there" }), Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(model.places.contains { $0.id == "on disk there" })
    }

    /// A read whose landmark icons couldn't be read leaves earlier landmark sightings standing,
    /// and holds back museum-like fill-ins that no sighting speaks for.
    func testALandmarkReadThatFailedRetiresNoLandmark() async throws {
        let model = StreetPlacesViewModel(search: { center, _ in
            [IndoorPOI(id: "library", name: "Brooklyn Public Library", category: .other, level: nil, coordinate: center,
                       hint: "MKPOICategoryLibrary"),
             IndoorPOI(id: "museum", name: "City Reliquary", category: .other, level: nil,
                       coordinate: CLLocationCoordinate2D(latitude: center.latitude + 0.0003, longitude: center.longitude),
                       hint: "MKPOICategoryMuseum"),
             IndoorPOI(id: "bank", name: "Chase", category: .service, level: nil,
                       coordinate: CLLocationCoordinate2D(latitude: center.latitude - 0.0003, longitude: center.longitude),
                       hint: "MKPOICategoryBank")]
        })
        model.cameraChanged(center: here, distance: 300, enabled: true)
        try await waitForPlaces(model, count: 3)
        let library = try XCTUnwrap(model.places.first { $0.id == "library" })
        model.baseMapPlacesChanged([StreetPlaceStyle.BaseLabel(name: "Brooklyn Public Library", coordinate: library.coordinate,
                                                               isLandmark: true)], over: area(around: here))
        XCTAssertEqual(Set(model.fillIns.map(\.id)), ["museum", "bank"])
        var noLandmarks = area(around: here)
        noLandmarks.landmarksRead = false
        model.baseMapPlacesChanged([], over: noLandmarks)
        XCTAssertEqual(model.fillIns.map(\.id), ["bank"])            // library still named; museum waits
    }

    /// Turned off and on at the same camera: nothing from before is drawn, and a read still on
    /// its way from before is ignored.
    func testStoppingForgetsTheStreetAndIgnoresLateReads() async throws {
        let model = try await loadedStreetModel()
        model.baseMapPlacesChanged([], over: area(around: here))
        XCTAssertEqual(model.fillIns.count, 2)
        model.stop()
        XCTAssertTrue(model.fillIns.isEmpty)
        model.baseMapPlacesChanged([], over: area(around: here))                // late, from before
        model.cameraChanged(center: here, distance: 300, enabled: true)
        try await waitForPlaces(model, count: 3)
        XCTAssertTrue(model.fillIns.isEmpty)                                    // waits for a fresh read
        model.baseMapPlacesChanged([], over: area(around: here))
        XCTAssertEqual(model.fillIns.count, 2)
    }

    /// Where fill-ins are placed before Standard's labels (the `.top` slot), a label that goes
    /// missing next to a drawn fill-in was crowded out, not dropped: its shop stays named, and
    /// reads at a still camera keep giving the same set.
    func testACrowdedOutLabelStillNamesItsShopWhenFillInsGoFirst() async throws {
        let first = try await loadedStreetModel(streetModel(fillInsPlacedFirst: true))
        let cafe = try XCTUnwrap(first.places.first { $0.id == "cafe" })
        first.baseMapPlacesChanged([StreetPlaceStyle.BaseLabel(name: "Devoción", coordinate: cafe.coordinate)],
                                   over: area(around: here, zoom: 16))
        XCTAssertEqual(first.fillIns.map(\.id), ["bank"])
        first.baseMapPlacesChanged([], over: area(around: here, zoom: 16))     // the bank's disc crowds the label out
        XCTAssertEqual(first.fillIns.map(\.id), ["bank"])
        first.baseMapPlacesChanged([], over: area(around: here, zoom: 16))
        XCTAssertEqual(first.fillIns.map(\.id), ["bank"])

        // Fill-ins placed first, but none near the label: it was dropped, and is retired.
        let lone = try await loadedStreetModel(streetModel(fillInsPlacedFirst: true))
        lone.baseMapPlacesChanged([StreetPlaceStyle.BaseLabel(name: "Devoción", coordinate: cafe.coordinate)],
                                  over: area(around: here, zoom: 19))                          // 60 pt ≈ 7 m here
        lone.baseMapPlacesChanged([], over: area(around: here, zoom: 19))
        XCTAssertEqual(Set(lone.fillIns.map(\.id)), ["cafe", "bank"])

        // Placed after Standard (`.middle`), the same read means Standard dropped it.
        let after = try await loadedStreetModel()
        after.baseMapPlacesChanged([StreetPlaceStyle.BaseLabel(name: "Devoción", coordinate: cafe.coordinate)],
                                   over: area(around: here, zoom: 16))
        after.baseMapPlacesChanged([], over: area(around: here, zoom: 16))
        XCTAssertEqual(Set(after.fillIns.map(\.id)), ["cafe", "bank"])
    }

    /// An empty answer held in memory goes stale like one on disk: the square is asked again.
    func testAnEmptySquareIsAskedAgainOnceStale() async throws {
        let calls = CallCounter()
        let model = StreetPlacesViewModel(search: { center, _ in
            // Empty the first time round, a cafe after.
            guard await calls.next() > 9 else { return [] }
            return [IndoorPOI(id: "cafe \(center.latitude)", name: "Devoción", category: .food, level: nil, coordinate: center,
                              hint: "MKPOICategoryCafe")]
        }, gaps: (0.01, 0.01), emptyLifetime: 1.5)
        model.cameraChanged(center: here, distance: 300, enabled: true)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertTrue(model.places.isEmpty)
        try await Task.sleep(for: .milliseconds(1_200))                         // past the lifetime
        model.cameraChanged(center: here, distance: 300, enabled: true)          // back on the same square
        let deadline = Date().addingTimeInterval(2)
        while model.places.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(model.places.isEmpty)
    }

    /// Where fill-ins go first, checking every label against every drawn fill-in stays cheap.
    func testCrowdingChecksStayCheapOnADenseBlock() async throws {
        let model = StreetPlacesViewModel(search: { center, _ in
            (0..<300).map { i in
                IndoorPOI(id: "p\(i)", name: "Place\(i)", category: .shop, level: nil,
                          coordinate: CLLocationCoordinate2D(latitude: center.latitude + Double(i % 20) * 0.00005,
                                                             longitude: center.longitude + Double(i / 20) * 0.00005),
                          hint: "MKPOICategoryStore")
            }
        }, fillInsPlacedFirst: true)
        model.cameraChanged(center: here, distance: 300, enabled: true)
        try await waitForPlaces(model, count: 300)
        let cell = StreetPlacesViewModel.Cell(here).center
        let labels = (0..<300).map { i in
            StreetPlaceStyle.BaseLabel(name: "Label\(i)", coordinate: CLLocationCoordinate2D(
                latitude: cell.latitude + Double(i % 20) * 0.00005 + 0.00002, longitude: cell.longitude + Double(i / 20) * 0.00005))
        }
        model.baseMapPlacesChanged(labels, over: area(around: here))
        XCTAssertEqual(model.fillIns.count, 300)
        let start = Date()
        model.baseMapPlacesChanged([], over: area(around: here))
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.05)
    }

    /// Turned or tilted past the latest read, the fill-ins are put away until the next one.
    func testFillInsWaitForAReadAfterATurn() async throws {
        let model = try await loadedStreetModel()
        model.baseMapPlacesChanged([], over: area(around: here))
        XCTAssertEqual(model.layerContent(dark: true).features.count, 2)
        model.setFillInsSuspended(true)
        XCTAssertTrue(model.layerContent(dark: true).features.isEmpty)
        XCTAssertFalse(model.layerContent(dark: true).images.isEmpty)                 // no image churn
        model.baseMapPlacesChanged([], over: area(around: here, bearing: 90))
        XCTAssertFalse(model.fillInsSuspended)
        XCTAssertEqual(model.layerContent(dark: true).features.count, 2)
    }

    /// A hundred reads that change nothing build the layer once.
    func testReadsThatChangeNothingDoNotRebuildTheLayer() async throws {
        let model = try await loadedStreetModel()
        model.baseMapPlacesChanged([], over: area(around: here))
        _ = model.layerContent(dark: true)
        let built = model.layerBuilds
        for _ in 0..<100 {
            var again = area(around: here)
            again.readAt = ProcessInfo.processInfo.systemUptime
            model.baseMapPlacesChanged([], over: again)
            _ = model.layerContent(dark: true)
        }
        XCTAssertEqual(model.layerBuilds, built)
    }

    /// Off and on again quickly at one camera: a read sent before the stop, landing after the
    /// restart, is ignored; one sent after counts.
    func testAReadFromBeforeAQuickOffAndOnIsIgnored() async throws {
        let model = try await loadedStreetModel()
        var before = area(around: here)
        before.readAt = ProcessInfo.processInfo.systemUptime
        model.stop()
        model.cameraChanged(center: here, distance: 300, enabled: true)
        try await waitForPlaces(model, count: 3)
        model.baseMapPlacesChanged([], over: before)
        XCTAssertTrue(model.fillIns.isEmpty)
        var after = area(around: here)
        after.readAt = ProcessInfo.processInfo.systemUptime
        model.baseMapPlacesChanged([], over: after)
        XCTAssertEqual(model.fillIns.count, 2)
    }

    /// Tilted past 60° no ground vouches, so nothing shows even though a read at 55° is within
    /// the tilt band; a failed read keeps them away; a usable read brings them back.
    func testTiltedPastTheHeldGroundTheFillInsStayAway() async throws {
        let model = try await loadedStreetModel()
        model.baseMapPlacesChanged([], over: area(around: here, pitch: 55))
        XCTAssertEqual(model.fillIns.count, 2)
        model.setFillInsSuspended(true)                                            // the surface saw 62°
        model.baseMapPlacesChanged([], over: StreetPlaceStyle.Coverage(corners: [], distance: 300, pitch: 62, style: "explore"))
        XCTAssertTrue(model.fillIns.isEmpty)
        XCTAssertTrue(model.fillInsSuspended)
        // A failed read at 50° (no ground): still away.
        model.baseMapPlacesChanged([], over: StreetPlaceStyle.Coverage(corners: [], distance: 300, pitch: 50, style: "explore"))
        XCTAssertTrue(model.fillInsSuspended)
        XCTAssertTrue(model.layerContent(dark: true).features.isEmpty)
        // A usable read at 50°: back.
        model.baseMapPlacesChanged([], over: area(around: here, pitch: 50))
        XCTAssertFalse(model.fillInsSuspended)
        XCTAssertEqual(model.layerContent(dark: true).features.count, 2)
    }

    /// Reading the same view again and again doesn't crowd out what was read elsewhere.
    func testRepeatedReadsOfOneViewKeepTheOthers() async throws {
        let model = try await loadedStreetModel()
        model.baseMapPlacesChanged([], over: area(around: here))
        for _ in 0..<(StreetPlacesViewModel.coverageLimit + 5) {
            var again = area(around: away, span: 0.001)
            again.readAt = ProcessInfo.processInfo.systemUptime
            model.baseMapPlacesChanged([], over: again)
        }
        XCTAssertEqual(model.fillIns.count, 2)                      // the read over `here` still counts
    }

    /// The layer never shows further out than the street search reaches.
    func testTheFillInsNeverShowPastTheSearchesReach() async throws {
        let model = try await loadedStreetModel()
        model.baseMapPlacesChanged([], over: StreetPlaceStyle.Coverage(corners: [], distance: 400, zoom: 17.1, reachZoom: 16.9,
                                                                       style: "explore"))
        XCTAssertEqual(model.zoomBand.lowerBound, 16.9, accuracy: 1e-9)
        XCTAssertEqual(model.zoomBand.upperBound, 17.35, accuracy: 1e-9)
    }

    /// The ground on screen is searched at the quick pace, the squares round it at the slow one.
    func testOffScreenSquaresWaitLonger() async throws {
        let times = SearchLog()
        let model = StreetPlacesViewModel(search: { center, _ in
            await times.note(center)
            return []
        }, gaps: (0.02, 0.4))
        model.cameraChanged(center: here, distance: 300, enabled: true)
        let deadline = Date().addingTimeInterval(2)
        while await times.count < 3, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let stamps = await times.stamps
        XCTAssertGreaterThanOrEqual(stamps.count, 3)
        XCTAssertGreaterThanOrEqual(stamps[2].timeIntervalSince(stamps[1]), 0.35)
    }

    /// Two branches of one name a block apart both stay; one shop from two searches is one.
    func testTwoBranchesOfOneNameBothStay() {
        let a = poi("Starbucks", .food, lat: 28.54050), b = poi("Starbucks", .food, lat: 28.54100)
        let branch = IndoorPOI(id: "other", name: b.name, category: b.category, level: nil, coordinate: b.coordinate)
        XCTAssertEqual(StreetPlacesViewModel.merged([a, branch]).count, 2)               // 55 m apart
        XCTAssertEqual(StreetPlacesViewModel.merged([a, a]).count, 1)                    // the same id
        let straight = poi("Joe's Pizza", .food, lat: 28.54050)
        let curly = IndoorPOI(id: "curly", name: "Joe\u{2019}s Pizza", category: .food, level: nil,
                              coordinate: CLLocationCoordinate2D(latitude: 28.54054, longitude: -81.4666))
        XCTAssertEqual(StreetPlacesViewModel.merged([straight, curly]).count, 1)          // one shop, two apostrophes
    }

    func testTheSameShopFromTwoSearchesIsNamedOnce() {
        let a = poi("Kres Chophouse", .food, lat: 28.54050), b = poi("KRES Chophouse", .food, lat: 28.54060)
        let far = IndoorPOI(id: "far branch", name: a.name, category: a.category, level: nil,
                            coordinate: CLLocationCoordinate2D(latitude: 28.55, longitude: a.coordinate.longitude))
        let twin = IndoorPOI(id: "other", name: b.name, category: b.category, level: nil, coordinate: b.coordinate)
        XCTAssertEqual(StreetPlacesViewModel.merged([a, twin, far]).count, 2)
    }

    func testStreetSquaresTileAndSearchReachesTheCorners() {
        let cell = StreetPlacesViewModel.Cell(CLLocationCoordinate2D(latitude: 28.5383, longitude: -81.3792))
        XCTAssertEqual(cell.block.count, 9)
        XCTAssertTrue(cell.block.contains(cell))
        XCTAssertEqual(StreetPlacesViewModel.Cell(cell.center), cell)
        let halfDiagonal = StreetPlacesViewModel.cellSize * 111_320 * 0.5 * 2.0.squareRoot()
        XCTAssertGreaterThanOrEqual(StreetPlacesViewModel.searchRadius, halfDiagonal)
    }
}

/// Counts calls from any task.
private actor CallCounter {
    private var value = 0
    func next() -> Int { value += 1; return value }
}

/// When each search was asked for.
private actor SearchLog {
    private(set) var stamps: [Date] = []
    var count: Int { stamps.count }
    func note(_ center: CLLocationCoordinate2D) { stamps.append(Date()) }
}

/// The radius of each search asked for.
private actor RadiusLog {
    private var radii: [Double] = []
    var count: Int { radii.count }
    var small: Int { radii.filter { $0 < StreetPlacesViewModel.searchRadius }.count }
    func note(_ radius: Double) { radii.append(radius) }
}
