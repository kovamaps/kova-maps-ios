import CoreLocation
import Testing
@testable import Waypoint

@MainActor
struct AirportArrivalTests {
    let terminal = CLLocation(latitude: 40.6442, longitude: -73.7826)
    let elsewhere = CLLocation(latitude: 40.75, longitude: -73.99)

    @Test func returnPinDoesNotPostToCarPlay() async throws {
        let search = SearchViewModel()
        let previous = CarHandoff.shared.latest
        search.selectParkedCar(ParkedCar(latitude: terminal.coordinate.latitude,
                                         longitude: terminal.coordinate.longitude, parkedAt: Date()))
        let result = try #require(search.selectedResult)
        let detail = PlaceDetailViewModel()
        await detail.load(for: result)
        #expect(detail.place?.displayName?.text == "Parked Car")
        #expect(detail.place?.location?.latitude == terminal.coordinate.latitude)
        let directions = DirectionsViewModel()
        directions.start(destination: result, from: nil)
        #expect(directions.mode == .walking)
        #expect(CarHandoff.shared.latest == previous)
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

    @Test func airportDriveDefersParkingAndCancelsOnReplacement() {
        let navigation = NavigationViewModel()
        navigation.start(route: DebugNavigationFixture.route, destinationName: "JFK",
                         destinationCoordinate: terminal.coordinate)
        navigation.finishParking(at: elsewhere)
        #expect(navigation.airportArrival == nil)
        navigation.finishParking(at: terminal, replacingTrip: true)
        #expect(navigation.airportArrival == nil)
        navigation.finishParking(at: terminal)
        navigation.end()
        #expect(navigation.airportArrival?.airport.shortName == "JFK")
        navigation.start(route: DebugNavigationFixture.route, destinationName: "Next",
                         destinationCoordinate: elsewhere.coordinate)
        #expect(navigation.airportArrival == nil)
        navigation.end()
    }
}
