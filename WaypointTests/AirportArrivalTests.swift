import CoreLocation
import Foundation
import Testing
@testable import Waypoint

@MainActor
struct AirportArrivalTests {
    let terminal = CLLocation(latitude: 40.6442, longitude: -73.7826)
    let elsewhere = CLLocation(latitude: 40.75, longitude: -73.99)

    private let settings = UserDefaults(suiteName: "AirportArrivalTests-\(UUID())")!
    private let backing = MemoryKV()
    private var parking: ParkedCarStore { ParkedCarStore(store: backing, defaults: settings) }

    @Test func returnPinDoesNotPostToCarPlay() async throws {
        let handoff = CarHandoff()
        let search = SearchViewModel(carHandoff: handoff)
        search.selectParkedCar(ParkedCar(latitude: terminal.coordinate.latitude,
                                         longitude: terminal.coordinate.longitude, parkedAt: Date()))
        let result = try #require(search.selectedResult)
        let detail = PlaceDetailViewModel()
        await detail.load(for: result)
        #expect(detail.place?.displayName?.text == "Parked Car")
        #expect(detail.place?.location?.latitude == terminal.coordinate.latitude)
        let directions = DirectionsViewModel(defaults: settings, carHandoff: handoff)
        directions.start(destination: result, from: nil)
        #expect(directions.mode == .walking)
        #expect(handoff.latest == nil)
        directions.stop()
        #expect(directions.mode == .automobile)
        directions.start(destination: result, from: nil)
        directions.start(destination: result.mapItem, from: nil)
        #expect(directions.mode == .automobile)
        #expect(handoff.latest != nil)
        directions.stop()
    }

    @Test func directoryOnlyOffersMappedGatesAtThisAirport() throws {
        let arrival = try #require(AirportArrival(destination: terminal.coordinate, fix: elsewhere,
                                                  session: 0, venues: KnownVenue.bundled))
        #expect(arrival.fix == nil)
        #expect(arrival.gates(in: []).isEmpty)
        let row = IndoorPOI(id: "gate", name: "Gate", category: .gate, level: nil, coordinate: terminal.coordinate)
        let shop = IndoorPOI(id: "shop", name: "Shop", category: .shop, level: nil, coordinate: terminal.coordinate)
        let remote = IndoorPOI(id: "other", name: "Gate", category: .gate, level: nil, coordinate: elsewhere.coordinate)
        #expect(arrival.gates(in: [shop, remote, row]).map(\.id) == [row.id])
        #expect(AirportArrival(destination: elsewhere.coordinate, fix: terminal,
                               session: 0, venues: KnownVenue.bundled) == nil)
    }

    @Test func gateFloorsUseTheFullDirectoryUnlessCalibrated() {
        let gate = IndoorPOI(id: "g", name: "Gate", category: .gate, level: 1, coordinate: terminal.coordinate)
        let shop = IndoorPOI(id: "s", name: "Shop", category: .shop, level: 0, coordinate: terminal.coordinate)
        #expect(!IndoorDirectoryView.countsFromZero(in: [gate], settled: nil))
        #expect(IndoorDirectoryView.countsFromZero(in: [gate, shop], settled: nil))
        #expect(!IndoorDirectoryView.countsFromZero(in: [gate, shop], settled: false))
    }

    @Test func overlappingVenueDoesNotHideAirport() throws {
        let shop = KnownVenue(name: "Store", shortName: "Store", center: terminal.coordinate, radius: 20)
        let arrival = try #require(AirportArrival(destination: terminal.coordinate, fix: terminal,
                                                 session: 0, venues: [shop] + KnownVenue.bundled))
        #expect(arrival.airport.shortName == "JFK")
    }

    @Test func carPlayEndPersistsOuterLotUntilDropOff() throws {
        let store = parking
        store.park(at: elsewhere.coordinate)
        let previous = store.parkedCar
        let navigation = NavigationViewModel(parking: store)
        navigation.start(route: DebugNavigationFixture.route, destinationName: "JFK",
                         destinationCoordinate: terminal.coordinate, origin: .carPlay)
        let lot = CLLocation(latitude: 40.665, longitude: -73.799)
        CarPlayController.endNavigation(navigation, at: lot, forPreview: false) {
            #expect(navigation.isActive)
            #expect(store.parkedCar?.latitude == lot.coordinate.latitude)
        }
        #expect(!navigation.isActive)
        #expect(navigation.airportArrival?.airport.shortName == "JFK")
        let reopened = parking
        let choice = try #require(reopened.airportArrival)
        #expect(reopened.parkedCar == store.parkedCar)
        reopened.resolve(choice, parked: false)
        #expect(reopened.parkedCar == previous)
        #expect(parking.parkedCar == previous)
        #expect(parking.airportArrival == nil)
    }

    @Test func restoredChoiceKeepsCaptureTimeAndRechecksConsent() throws {
        let store = parking
        let arrival = try #require(AirportArrival(destination: terminal.coordinate, fix: terminal,
                                                  session: AccountSession.generation, venues: KnownVenue.bundled))
        store.capture(arrival)
        let reopened = parking
        let choice = try #require(reopened.airportArrival)
        #expect(reopened.resolve(choice, parked: true))
        #expect(parking.parkedCar == arrival.tentativePin)
        #expect(parking.airportArrival == nil)
        reopened.forget()
        reopened.capture(arrival)
        settings.set(false, forKey: ParkedCarStore.rememberParkingKey)
        defer { settings.removeObject(forKey: ParkedCarStore.rememberParkingKey) }
        #expect(!reopened.resolve(arrival, parked: true))
        #expect(reopened.parkedCar == nil)
        reopened.capture(arrival)
        #expect(backing.storage.isEmpty)
    }

    @Test func scopeNotificationClearsPendingArrivalAndTentativePin() throws {
        let center = NotificationCenter()
        let store = ParkedCarStore(store: backing, defaults: settings, scope: .guest, followsAccount: true,
                                   notifications: center)
        let navigation = NavigationViewModel(parking: store)
        navigation.start(route: DebugNavigationFixture.route, destinationName: "JFK",
                         destinationCoordinate: terminal.coordinate)
        navigation.finishParking(at: terminal)
        navigation.end()
        let arrival = try #require(navigation.airportArrival)
        center.post(name: UserDataScope.didChange, object: UserDataScope.account("next"))
        #expect(navigation.airportArrival == nil)
        #expect(store.parkedCar == nil)
        #expect(!store.resolve(arrival, parked: true))
        #expect(parking.airportArrival == nil)
    }

    @Test func ordinaryDriveStillParksImmediately() {
        let navigation = NavigationViewModel(parking: parking)
        navigation.start(route: DebugNavigationFixture.route, destinationName: "Home",
                         destinationCoordinate: elsewhere.coordinate)
        navigation.finishParking(at: elsewhere)
        navigation.end()
        #expect(navigation.airportArrival == nil)
        #expect(parking.parkedCar?.latitude == elsewhere.coordinate.latitude)
    }

    @Test func airportDriveCancelsOnReplacement() {
        let navigation = NavigationViewModel(parking: parking)
        navigation.start(route: DebugNavigationFixture.route, destinationName: "JFK",
                         destinationCoordinate: terminal.coordinate)
        CarPlayController.endNavigation(navigation, at: terminal, forPreview: true) {}
        #expect(navigation.airportArrival == nil)
        #expect(parking.parkedCar == nil)
        navigation.start(route: DebugNavigationFixture.route, destinationName: "JFK",
                         destinationCoordinate: terminal.coordinate)
        #expect(navigation.airportArrival == nil)
        navigation.finishParking(at: terminal)
        navigation.end()
        #expect(navigation.airportArrival?.airport.shortName == "JFK")
        navigation.start(route: DebugNavigationFixture.route, destinationName: "Next",
                         destinationCoordinate: elsewhere.coordinate)
        #expect(navigation.airportArrival == nil)
        #expect(parking.parkedCar == nil)
        navigation.end()
    }

    /// An airport drive ended at an off-site lot (JFK Lot 9, ~2.7 km out) still saves the car,
    /// as the base branch did, rather than saving nothing.
    @Test func offSiteLotStillParks() {
        let lot9 = CLLocation(coordinate: CLLocationCoordinate2D(latitude: 40.6610, longitude: -73.8050),
                              altitude: 0, horizontalAccuracy: 10, verticalAccuracy: -1, timestamp: Date())
        let navigation = NavigationViewModel(parking: parking)
        navigation.start(route: DebugNavigationFixture.route, destinationName: "JFK",
                         destinationCoordinate: terminal.coordinate)
        navigation.finishParking(at: lot9)
        navigation.end()
        #expect(parking.parkedCar?.latitude == lot9.coordinate.latitude)
    }
}
