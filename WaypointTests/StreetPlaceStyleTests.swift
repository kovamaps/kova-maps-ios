import CoreLocation
import Foundation
import Testing
@testable import Waypoint

struct StreetPlaceStyleTests {
    private static let corner = CLLocationCoordinate2D(latitude: 40.6782, longitude: -73.9442)

    /// `metres` north of the corner.
    private static func north(_ metres: Double) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: corner.latitude + metres / 111_195, longitude: corner.longitude)
    }

    private static func poi(_ name: String, _ hint: String?, at coordinate: CLLocationCoordinate2D = corner,
                            id: String? = nil) -> IndoorPOI {
        IndoorPOI(id: id ?? name, name: name, category: .shop, level: nil, coordinate: coordinate, hint: hint)
    }

    private static func base(_ name: String, at coordinate: CLLocationCoordinate2D = corner) -> StreetPlaceStyle.BasePlace {
        StreetPlaceStyle.BasePlace(name: name, coordinate: coordinate)
    }

    private static func fill(_ places: [IndoorPOI], _ base: [StreetPlaceStyle.BasePlace]) -> [String] {
        StreetPlaceStyle.fillIns(places, baseMap: base).map(\.id)
    }

    // MARK: Categories

    @Test func servicesGetTheirOwnGlyphsNotAGreyDot() {
        #expect(StreetPlaceStyle.look(forHint: "MKPOICategoryBank", name: "Chase")?.family == .money)
        #expect(StreetPlaceStyle.look(forHint: "MKPOICategoryGasStation", name: "Shell")?.symbol == "fuelpump.fill")
        #expect(StreetPlaceStyle.look(forHint: "MKPOICategoryFitnessCenter", name: "Blink")?.family == .fitness)
        #expect(StreetPlaceStyle.look(forHint: "MKPOICategoryPharmacy", name: "CVS")?.family == .health)
    }

    @Test func anchorsArePlacedBeforeSmallShops() throws {
        let supermarket = try #require(StreetPlaceStyle.look(forHint: "MKPOICategoryFoodMarket", name: "Key Food"))
        let hotel = try #require(StreetPlaceStyle.look(forHint: "MKPOICategoryHotel", name: "Hilton"))
        let cinema = try #require(StreetPlaceStyle.look(forHint: "MKPOICategoryMovieTheater", name: "AMC"))
        let salon = try #require(StreetPlaceStyle.look(forHint: "MKPOICategoryBeauty", name: "Nail Spa"))
        let laundry = try #require(StreetPlaceStyle.look(forHint: "MKPOICategoryLaundry", name: "Wash"))
        for anchor in [supermarket, hotel, cinema] {
            #expect(anchor.rank < salon.rank)
            #expect(anchor.rank < laundry.rank)
        }
    }

    @Test func whatIsNotAStorefrontIsDropped() {
        for hint in ["PublicTransport", "Park", "ATM", "Parking", "Restroom", "Mailbox", "Beach", "Airport"] {
            #expect(StreetPlaceStyle.look(forHint: "MKPOICategory\(hint)", name: "Somewhere") == nil, "\(hint)")
        }
    }

    @Test func uncategorisedAndUnknownPlacesAreDropped() {
        // Apple files offices, agencies, people and events without a category: not storefronts.
        #expect(StreetPlaceStyle.look(forHint: nil, name: "VIVIV Marketing") == nil)
        #expect(StreetPlaceStyle.look(forHint: "MKPOICategoryNewThing", name: "Thing") == nil)
    }

    @Test func storesTakeTheirGlyphFromTheName() {
        func symbol(_ name: String) -> String? { StreetPlaceStyle.look(forHint: "MKPOICategoryStore", name: name)?.symbol }
        #expect(symbol("Trader Joe's") == "cart.fill")
        #expect(symbol("Brooklyn Wine Exchange") == "wineglass.fill")
        #expect(symbol("Greenlight Bookstore") == "book.fill")
        #expect(symbol("Something Else") == "bag.fill")
    }

    @Test func storeGlyphsMatchWholeWordsOnly() {
        func symbol(_ name: String) -> String? { StreetPlaceStyle.look(forHint: "MKPOICategoryStore", name: name)?.symbol }
        #expect(symbol("Carpet One") == "bag.fill")        // not "pet"
        #expect(symbol("Fireplace Shop") == "bag.fill")    // not "ace "
        #expect(symbol("Delicious Things") == "bag.fill")  // not "deli"
        #expect(symbol("Pet Supplies Plus") == "pawprint.fill")
        #expect(symbol("Ace Hardware") == "hammer.fill")
    }

    @Test func everyFamilyHasAValidColourAndReadableText() {
        for family in StreetPlaceStyle.Family.allCases {
            let rgb = family.rgb
            #expect((0...1).contains(rgb.red) && (0...1).contains(rgb.green) && (0...1).contains(rgb.blue))
            #expect(family.textColor(isDark: true).hasPrefix("rgb("))
            #expect(family.textColor(isDark: true) != family.textColor(isDark: false))
        }
    }

    @Test func labelsFollowTheMapsLightNotJustThePhone() {
        #expect(MapLook.night.isDark(systemIsDark: false))
        #expect(MapLook.dusk.isDark(systemIsDark: false))
        #expect(!MapLook.day.isDark(systemIsDark: true))
        #expect(MapLook.auto.isDark(systemIsDark: true))
        #expect(!MapLook.auto.isDark(systemIsDark: false))
    }

    // MARK: Names

    @Test func namesNormalise() {
        #expect(StreetPlaceStyle.normalized("The Bean & Leaf Café") == "bean and leaf cafe")
        #expect(StreetPlaceStyle.normalized("Joe's Pizza") == "joes pizza")
        #expect(StreetPlaceStyle.normalized("McDonald’s") == StreetPlaceStyle.normalized("McDonalds"))
        #expect(StreetPlaceStyle.normalized("St. Mark's Comics") == "st marks comics")
        #expect(StreetPlaceStyle.normalized("The") == "the")
        #expect(StreetPlaceStyle.normalized("  ") == "")
    }

    // MARK: Duplicates

    @Test func aShopTheBaseMapAlreadyNamesNearbyIsNotDrawnTwice() {
        #expect(Self.fill([Self.poi("The Bean & Leaf Café", "MKPOICategoryCafe", at: Self.north(40))],
                          [Self.base("Bean and Leaf Cafe")]).isEmpty)
        #expect(Self.fill([Self.poi("McDonald's", "MKPOICategoryRestaurant", at: Self.north(60))],
                          [Self.base("McDonalds")]).isEmpty)
    }

    @Test func theSameNameCountsUpTo90Metres() {
        #expect(Self.fill([Self.poi("Starbucks", "MKPOICategoryCafe", at: Self.north(85))], [Self.base("Starbucks")]).isEmpty)
        #expect(Self.fill([Self.poi("Starbucks", "MKPOICategoryCafe", at: Self.north(95))], [Self.base("Starbucks")]) == ["Starbucks"])
    }

    @Test func aChainsNextBranchIsStillDrawn() {
        #expect(Self.fill([Self.poi("Starbucks", "MKPOICategoryCafe", at: Self.north(400))], [Self.base("Starbucks")]) == ["Starbucks"])
    }

    @Test func aNameRunningOnFromAnotherIsTheSamePlaceClose() {
        let places = [
            Self.poi("CVS", "MKPOICategoryPharmacy", at: Self.north(30)),
            Self.poi("Joe's Pizza Broadway", "MKPOICategoryRestaurant", at: Self.north(1_030)),
        ]
        let base = [Self.base("CVS Pharmacy"), Self.base("Joe's Pizza", at: Self.north(1_000))]
        #expect(Self.fill(places, base).isEmpty)
    }

    @Test func aNameRunningOnFromAnotherFurtherOffIsADifferentShop() {
        // "Union Market" and "Union Market Café" 60 m apart: different places.
        #expect(Self.fill([Self.poi("Union Market Café", "MKPOICategoryCafe", at: Self.north(60))],
                          [Self.base("Union Market")]) == ["Union Market Café"])
        // A shared first word alone never counts.
        #expect(Self.fill([Self.poi("Union Hall", "MKPOICategoryNightlife", at: Self.north(30))],
                          [Self.base("Union Market")]) == ["Union Hall"])
    }

    @Test func aFillInRightBesideAnyBaseLabelGivesWay() {
        // The two labels would collide; Mapbox's is drawn and Apple's is not.
        #expect(Self.fill([Self.poi("Chase", "MKPOICategoryBank", at: Self.north(10))], [Self.base("Key Food")]).isEmpty)
        #expect(Self.fill([Self.poi("Chase", "MKPOICategoryBank", at: Self.north(35))], [Self.base("Key Food")]) == ["Chase"])
    }

    @Test func droppedCategoriesAndBlankNamesNeverFillIn() {
        let places = [
            Self.poi("Atlantic Av–Barclays Ctr", "MKPOICategoryPublicTransport"),
            Self.poi("Chase ATM", "MKPOICategoryATM"),
            Self.poi("  ", "MKPOICategoryCafe"),
            Self.poi("Corner Deli", "MKPOICategoryStore"),
        ]
        #expect(Self.fill(places, []) == ["Corner Deli"])
    }

    @Test func theClearanceHoldsFarNorthToo() {
        // At 60°N a degree of longitude is half as long; the grid has to widen with it.
        let oslo = CLLocationCoordinate2D(latitude: 60, longitude: 10.75)
        let east19 = CLLocationCoordinate2D(latitude: 60, longitude: 10.75 + 19 / (111_195 * cos(60 * Double.pi / 180)))
        #expect(Self.fill([Self.poi("Kaffebrenneriet", "MKPOICategoryCafe", at: east19)], [Self.base("Narvesen", at: oslo)]).isEmpty)
    }

    @Test func theClearanceShrinksCloseIn() {
        #expect(StreetPlaceStyle.clearance(cameraDistance: StreetPlacesViewModel.maxCameraDistance) == 20)
        #expect(StreetPlaceStyle.clearance(cameraDistance: 150) < 10)
        #expect(StreetPlaceStyle.clearance(cameraDistance: 10) == 6)
        // Two shops 9 m apart: one gives way from far out, both are named close in.
        let places = [Self.poi("Chase", "MKPOICategoryBank", at: Self.north(9))]
        #expect(StreetPlaceStyle.fillIns(places, baseMap: [Self.base("Key Food")],
                                         clearance: StreetPlaceStyle.clearance(cameraDistance: 450)).isEmpty)
        #expect(StreetPlaceStyle.fillIns(places, baseMap: [Self.base("Key Food")],
                                         clearance: StreetPlaceStyle.clearance(cameraDistance: 100)).map(\.id) == ["Chase"])
    }

    @Test func theGridGivesTheSameAnswerAsComparingEverything() {
        // A street's worth: 800 remembered labels and 450 places over about a kilometre.
        var generator = SystemRandomNumberGenerator()
        func scatter() -> CLLocationCoordinate2D {
            CLLocationCoordinate2D(latitude: Self.corner.latitude + Double.random(in: -0.005...0.005, using: &generator),
                                   longitude: Self.corner.longitude + Double.random(in: -0.006...0.006, using: &generator))
        }
        let names = ["Starbucks", "CVS", "CVS Pharmacy", "Joe's Pizza", "Key Food", "Chase", "Union Market", "Haenyeo"]
        let base = (0..<800).map { Self.base(names[$0 % names.count], at: scatter()) }
        let places = (0..<450).map { Self.poi(names[$0 % names.count], "MKPOICategoryStore", at: scatter(), id: "p\($0)") }

        let brute = places.filter { poi in
            let key = StreetPlaceStyle.normalized(poi.name)
            return !base.contains { b in
                let metres = StreetPlaceStyle.distance(poi.coordinate, b.coordinate)
                return metres <= 20 || (metres <= 90 && b.normalizedName == key)
                    || (metres <= 40 && (b.normalizedName.hasPrefix(key + " ") || key.hasPrefix(b.normalizedName + " ")))
            }
        }.map(\.id)
        #expect(Self.fill(places, base) == brute)
    }

    @Test func flatDistanceAgreesWithCoreLocation() {
        let a = Self.corner
        let b = CLLocationCoordinate2D(latitude: 40.6790, longitude: -73.9430)
        let core = CLLocation(latitude: a.latitude, longitude: a.longitude)
            .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
        #expect(abs(StreetPlaceStyle.distance(a, b) - core) < 1)
    }

    @Test func everyFillInBecomesOneFeatureWithItsImage() {
        let places = [
            Self.poi("Chase", "MKPOICategoryBank"),
            Self.poi("Citibank", "MKPOICategoryBank", at: Self.north(100)),
            Self.poi("Shell", "MKPOICategoryGasStation", at: Self.north(200)),
            Self.poi("Bus stop", "MKPOICategoryPublicTransport", at: Self.north(300)),
        ]
        let result = StreetPlaceLayers.features(places, isDark: true)
        #expect(result.items.count == 3)
        #expect(result.looks.count == 2)    // two banks share one disc
    }

    // MARK: When the base map is read

    @Test func theBaseMapIsReadOnlyWhereTheStreetSearchRuns() {
        // The same camera distance the street search uses, at any latitude.
        for latitude in [0.0, 40.7, 70.0] {
            let zooms = Array(stride(from: 14.0, through: 21.0, by: 0.05))
            guard let first = zooms.first(where: {
                MapboxBaseMapPlaceReads.covers(zoom: $0, latitude: latitude, height: 800)
            }) else {
                Issue.record("never in street range at latitude \(latitude)")
                continue
            }
            #expect(MapboxCameraBridge.distance(zoom: first, latitude: latitude, height: 800)
                    <= StreetPlacesViewModel.maxCameraDistance)
            #expect(MapboxCameraBridge.distance(zoom: first - 0.05, latitude: latitude, height: 800)
                    > StreetPlacesViewModel.maxCameraDistance)
        }
    }
}

/// A clock the test moves by hand.
@MainActor
private final class ManualSettleClock: MapboxSettleClock {
    private(set) var delay: TimeInterval?
    private var action: (@MainActor () -> Void)?

    func set(after delay: TimeInterval, _ fire: @escaping @MainActor () -> Void) {
        self.delay = delay
        action = fire
    }

    func cancel() { delay = nil; action = nil }

    func fire() {
        let action = self.action
        self.action = nil
        delay = nil
        action?()
    }
}

@MainActor
struct MapboxBaseMapPlaceReadsTests {
    @Test func readsAtOnceThenAtMostEveryTwoSecondsWhileMoving() {
        let clock = ManualSettleClock()
        let reads = MapboxBaseMapPlaceReads(clock: clock)
        var placeReads = 0
        let start = Date()
        func move(_ seconds: TimeInterval) {
            reads.cameraChanged(now: start + seconds, settled: {}, readPlaces: { placeReads += 1 })
        }
        move(0)
        #expect(placeReads == 1)
        for frame in 1...100 { move(Double(frame) / 60) }    // 1.7 s of pinch
        #expect(placeReads == 1)
        move(2.1)
        #expect(placeReads == 2)
        #expect(clock.delay == MapboxBaseMapPlaceReads.settleDelay)
    }

    @Test func aStoppedCameraSettlesOnceThenRereadsForLateTiles() {
        let clock = ManualSettleClock()
        let reads = MapboxBaseMapPlaceReads(clock: clock)
        var settled = 0
        var placeReads = 0
        reads.cameraChanged(now: Date(), settled: { settled += 1 }, readPlaces: { placeReads += 1 })
        let first = placeReads
        clock.fire()
        #expect(settled == 1)
        for delay in MapboxBaseMapPlaceReads.lateTileDelays {
            #expect(clock.delay == delay)
            clock.fire()
        }
        #expect(placeReads == first + MapboxBaseMapPlaceReads.lateTileDelays.count)
        #expect(clock.delay == nil)
        #expect(settled == 1)
    }

    @Test func idleAfterTheTimerDoesNotReportTheCameraAgain() {
        let clock = ManualSettleClock()
        let reads = MapboxBaseMapPlaceReads(clock: clock)
        var settled = 0
        reads.cameraChanged(now: Date(), settled: { settled += 1 }, readPlaces: {})
        clock.fire()                                         // the timer settles first
        #expect(settled == 1)
        let rereadOnly = reads.settledByIdle(readPlaces: {})
        #expect(rereadOnly)                                  // idle: re-read only
        // A fresh move, and idle before the timer: idle does the whole settle.
        reads.cameraChanged(now: Date(), settled: { settled += 1 }, readPlaces: {})
        let alreadySettled = reads.settledByIdle(readPlaces: {})
        #expect(!alreadySettled)
        #expect(clock.delay == MapboxBaseMapPlaceReads.lateTileDelays.first)
        clock.fire()
        #expect(settled == 1)                                // the timer doesn't settle it again
    }

    @Test func theFirstIdleAfterLoadingSettles() {
        let reads = MapboxBaseMapPlaceReads(clock: ManualSettleClock())
        let alreadySettled = reads.settledByIdle(readPlaces: {})
        #expect(!alreadySettled)
    }

    @Test func resetDropsWhatIsPendingAndInFlight() {
        let clock = ManualSettleClock()
        let reads = MapboxBaseMapPlaceReads(clock: clock)
        var placeReads = 0
        let token = reads.begin()
        reads.cameraChanged(now: .distantPast, settled: {}, readPlaces: { placeReads += 1 })
        reads.reset()
        #expect(!reads.isCurrent(token))
        #expect(clock.delay == nil)
        clock.fire()
        #expect(placeReads == 0)
    }

    @Test func anOvertakenReadIsStale() {
        let reads = MapboxBaseMapPlaceReads(clock: ManualSettleClock())
        let first = reads.begin()
        let second = reads.begin()
        #expect(!reads.isCurrent(first))
        #expect(reads.isCurrent(second))
    }
}

@MainActor
struct StreetPlacesFillInTests {
    private static let here = CLLocationCoordinate2D(latitude: 40.6752, longitude: -73.9812)

    private static func model() -> StreetPlacesViewModel {
        StreetPlacesViewModel(search: { center, _ in
            [IndoorPOI(id: "a", name: "Haenyeo", category: .food, level: nil, coordinate: center, hint: "MKPOICategoryRestaurant"),
             IndoorPOI(id: "b", name: "Nuts Factory", category: .shop, level: nil,
                       coordinate: CLLocationCoordinate2D(latitude: center.latitude + 0.0008, longitude: center.longitude),
                       hint: "MKPOICategoryStore")]
        })
    }

    private static func loaded(_ model: StreetPlacesViewModel) async throws {
        model.cameraChanged(center: here, distance: 300, enabled: true)
        for _ in 0..<40 where model.places.count < 2 { try await Task.sleep(for: .milliseconds(25)) }
        #expect(model.places.count >= 2)
    }

    @Test func nothingIsDrawnUntilTheBaseMapHasBeenReadSinceItArrived() async throws {
        let model = Self.model()
        let requests = model.baseMapReadRequests
        try await Self.loaded(model)
        #expect(model.baseMapReadRequests > requests)        // the map is asked to look again
        #expect(model.fillIns.isEmpty)
        // A read that began before the places came in says nothing about them.
        model.baseMapPlacesChanged([], startedAt: .distantPast)
        #expect(model.fillIns.isEmpty)
        // One that began after does, even when it found nothing.
        model.baseMapPlacesChanged([], startedAt: Date())
        #expect(Set(model.fillIns.map(\.id)) == ["a", "b"])
    }

    @Test func baseMapLabelsAreRememberedAndClearedOffTheStreet() async throws {
        let model = Self.model()
        try await Self.loaded(model)
        let haenyeo = try #require(model.places.first { $0.id == "a" }).coordinate
        model.baseMapPlacesChanged([(name: "Haenyeo", coordinate: haenyeo)], startedAt: Date())
        #expect(model.fillIns.map(\.id) == ["b"])

        // The next read no longer sees Haenyeo (it lost a collision): still not drawn twice.
        model.baseMapPlacesChanged([], startedAt: Date())
        #expect(model.fillIns.map(\.id) == ["b"])

        // Off the street the memory goes with the places, and a read landing late is ignored.
        model.cameraChanged(center: Self.here, distance: 5_000, enabled: true)
        model.baseMapPlacesChanged([(name: "Haenyeo", coordinate: haenyeo)], startedAt: Date())
        #expect(model.fillIns.isEmpty)
    }
}
