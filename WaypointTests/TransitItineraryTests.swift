import CoreLocation
import XCTest
@testable import Waypoint

/// The transit detail sheet lists what Google and the MTA data actually say. These pin the
/// mapping from Google's step list to the walks and rides the sheet shows, and the wording each
/// row uses, against the shapes real NYC trips come back in.
@MainActor
final class TransitItineraryTests: XCTestCase {
    private let timesSquare = CLLocationCoordinate2D(latitude: 40.7553, longitude: -73.9871)

    private func ride(_ line: String, from: String = "Times Sq-42 St", to: String = "Atlantic Av-Barclays Ctr") -> TransitStep {
        TransitStep(lineName: line, lineShortName: line, vehicle: "SUBWAY", departureStop: from,
                    arrivalStop: to, numStops: 9, headsign: "Flatbush Av-Brooklyn College", color: nil,
                    departureCoordinate: timesSquare)
    }

    private func walk(_ seconds: Double?) -> TransitItinerary.RawStep {
        .init(isWalk: true, rideIndex: nil, seconds: seconds)
    }

    private func board(_ index: Int, _ seconds: Double = 1200) -> TransitItinerary.RawStep {
        .init(isWalk: false, rideIndex: index, seconds: seconds)
    }

    private func walkMinutes(_ legs: [DirectionsLeg]) -> [Int?] {
        legs.map { leg in
            if case .walk(let minutes) = leg { return minutes }
            return nil
        }
    }

    func testBoardingNeedsCompleteApproachTiming() {
        func minutes(_ steps: [TransitItinerary.RawStep]) -> Int? {
            TransitItinerary.boardingWalk(steps: steps, rideCount: 1)
        }
        XCTAssertNil(minutes([]))
        XCTAssertNil(minutes([walk(nil), board(0)]))
        XCTAssertNil(minutes([walk(60), walk(0), board(0)]))
        XCTAssertNil(minutes([board(1)]))
        XCTAssertEqual(minutes([board(0)]), 0)
        XCTAssertEqual(minutes([walk(58), walk(4), board(0)]), 2)
    }

    func testBusBoardingUsesBundledPoleWithoutAnExitMatch() throws {
        var bus = TransitStep(lineName: "B82-SBS", lineShortName: nil, vehicle: "BUS",
                              departureStop: "Seaview Avenue", arrivalStop: "Unknown",
                              numStops: nil, headsign: nil, color: nil,
                              departureCoordinate: .init(latitude: 40.64302, longitude: -73.87813))
        let boarding = try XCTUnwrap(MTASubwayData.busBoarding(for: bus))
        XCTAssertEqual(boarding.line, "B82-SBS")
        XCTAssertEqual(boarding.stopID, "304083")
        bus.departureCoordinate = timesSquare
        XCTAssertNil(MTASubwayData.busBoarding(for: bus))
        XCTAssertNil(MTASubwayData.busBoarding(for: ride("2")))
    }

    // MARK: Legs

    func testWalkInstructionsAddUpToOneWalkAndTheFinalWalkIsKept() {
        let rides = [ride("2")]
        // Google splits each walk into one step per instruction: 3 + 2 + 0.5 min, then the ride,
        // then 1 + 3 min to the door.
        let legs = TransitItinerary.legs(
            steps: [walk(180), walk(120), walk(30), board(0), walk(60), walk(180)],
            rides: rides
        )
        XCTAssertEqual(legs.count, 3)
        XCTAssertEqual(walkMinutes(legs), [6, nil, 4])
    }

    func testTransferWalkSitsBetweenItsRides() {
        let rides = [ride("M15", to: "E 14 St"), ride("L", from: "1 Av", to: "Bedford Av")]
        let legs = TransitItinerary.legs(
            steps: [walk(240), board(0), walk(90), walk(45), board(1), walk(300)],
            rides: rides
        )
        XCTAssertEqual(walkMinutes(legs), [4, nil, 3, nil, 5])
        guard case .transit(let second) = legs[3] else { return XCTFail("expected the L") }
        XCTAssertEqual(second.displayLine, "L")
    }

    func testAnInStationTransferHasNoWalkBetweenRides() {
        let rides = [ride("2", to: "Chambers St"), ride("3", from: "Chambers St")]
        let legs = TransitItinerary.legs(steps: [walk(120), board(0), board(1)], rides: rides)
        XCTAssertEqual(walkMinutes(legs), [2, nil, nil])
    }

    func testAWalkWithNoKnownDurationIsLeftOutNotShownAsZero() {
        let legs = TransitItinerary.legs(steps: [walk(nil), walk(0), board(0), walk(.nan)], rides: [ride("2")])
        XCTAssertEqual(legs.count, 1)
    }

    func testStepsThatDontAccountForEveryRideFallBackToRidesOnly() {
        let rides = [ride("2"), ride("3")]
        let legs = TransitItinerary.legs(steps: [walk(120), board(0), walk(60)], rides: rides)
        XCTAssertEqual(walkMinutes(legs), [nil, nil])
        XCTAssertTrue(TransitItinerary.legs(steps: [], rides: rides).count == 2)
    }

    func testWalkMinutesRoundUp() {
        XCTAssertEqual(TransitItinerary.walkMinutes(seconds: 40), 1)
        XCTAssertEqual(TransitItinerary.walkMinutes(seconds: 360), 6)
        XCTAssertEqual(TransitItinerary.walkMinutes(seconds: 361), 7)
        XCTAssertNil(TransitItinerary.walkMinutes(seconds: 0))
        XCTAssertNil(TransitItinerary.walkMinutes(seconds: .infinity))
    }

    // MARK: Wording

    func testWalkTitlesNameWhereEachWalkLeads() {
        let legs: [DirectionsLeg] = [
            .walk(minutes: 4), .transit(ride("M15", from: "1 Av/E 42 St", to: "E 14 St")),
            .walk(minutes: 3), .transit(ride("L", from: "1 Av", to: "Bedford Av")), .walk(minutes: 5),
        ]
        XCTAssertEqual(TransitItinerary.walkTitle(at: 0, in: legs, destinationName: "Home"), "Walk to 1 Av/E 42 St")
        XCTAssertEqual(TransitItinerary.walkTitle(at: 2, in: legs, destinationName: "Home"), "Walk to 1 Av")
        XCTAssertEqual(TransitItinerary.walkTitle(at: 4, in: legs, destinationName: "Home"), "Walk to Home")
        XCTAssertEqual(TransitItinerary.walkTitle(at: 4, in: legs, destinationName: " "), "Walk to your destination")
        let unnamed: [DirectionsLeg] = [.walk(minutes: 2), .transit(ride("2", from: ""))]
        XCTAssertEqual(TransitItinerary.walkTitle(at: 0, in: unnamed, destinationName: "Home"), "Walk to your stop")
    }

    func testBoardAndExitTitles() {
        XCTAssertEqual(TransitItinerary.boardTitle(line: "2", isTransfer: false), "Board the 2")
        XCTAssertEqual(TransitItinerary.boardTitle(line: "L", isTransfer: true), "Transfer to the L")
        XCTAssertEqual(TransitItinerary.exitTitle(stop: "Atlantic Av-Barclays Ctr"), "Exit at Atlantic Av-Barclays Ctr")
        XCTAssertEqual(TransitItinerary.exitTitle(stop: "  "), "Get off")
    }

    func testHeadsignAndOperatorLines() {
        XCTAssertEqual(TransitItinerary.headsignText("Flatbush Av-Brooklyn College"), "Toward Flatbush Av-Brooklyn College")
        XCTAssertNil(TransitItinerary.headsignText(" "))
        XCTAssertNil(TransitItinerary.headsignText(nil))
        XCTAssertEqual(TransitItinerary.operatorText(vehicleName: "Subway", agency: "MTA New York City Transit"),
                       "Subway · MTA New York City Transit")
        XCTAssertEqual(TransitItinerary.operatorText(vehicleName: nil, agency: "NJ Transit"), "NJ Transit")
        XCTAssertEqual(TransitItinerary.operatorText(vehicleName: "Bus", agency: "bus"), "Bus")
        XCTAssertNil(TransitItinerary.operatorText(vehicleName: "", agency: nil))
    }

    func testRideSummaryDropsWhatIsntKnown() {
        XCTAssertEqual(TransitItinerary.rideSummary(numStops: 9, minutes: 21), "Ride 9 stops, 21 min")
        XCTAssertEqual(TransitItinerary.rideSummary(numStops: 1, minutes: nil), "Ride 1 stop")
        XCTAssertEqual(TransitItinerary.rideSummary(numStops: nil, minutes: 12), "12 min")
        XCTAssertEqual(TransitItinerary.rideSummary(numStops: 0, minutes: nil), "Ride")
        XCTAssertEqual(TransitItinerary.spokenRideSummary(numStops: 9, minutes: 1), "Ride 9 stops, 1 minute")
        XCTAssertEqual(TransitItinerary.rideMinutes(departureISO: "2026-12-11T19:49:00Z", arrivalISO: "2026-12-11T20:10:00Z"), 21)
        XCTAssertNil(TransitItinerary.rideMinutes(departureISO: "2026-12-11T19:49:00Z", arrivalISO: nil))
        XCTAssertNil(TransitItinerary.rideMinutes(departureISO: "2026-12-11T20:10:00Z", arrivalISO: "2026-12-11T19:49:00Z"))
    }

    func testTripFacts() {
        XCTAssertEqual(TransitItinerary.tripFacts(duration: "33 min", rideCount: 2, fare: "$2.90"),
                       "33 min · 1 transfer · $2.90 fare")
        XCTAssertEqual(TransitItinerary.tripFacts(duration: "20 min", rideCount: 1, fare: nil), "20 min · Direct")
        XCTAssertEqual(TransitItinerary.transfersText(rideCount: 3), "2 transfers")
        XCTAssertNil(TransitItinerary.tripFacts(duration: nil, rideCount: 0, fare: nil))
    }

    func testDepartureChipNeverClaimsOnTime() {
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(TransitItinerary.departureChipDetail(time: time, stopsAway: 2), "2 stops away")
        XCTAssertEqual(TransitItinerary.departureChipDetail(time: time, stopsAway: 1), "1 stop away")
        XCTAssertEqual(TransitItinerary.departureChipDetail(time: time, stopsAway: 0), "At the stop")
        XCTAssertEqual(TransitItinerary.departureChipDetail(time: time, stopsAway: nil),
                       Formatters.clockTime.string(from: time))
        XCTAssertEqual(TransitItinerary.departureChipAccessibilityLabel(minutes: 0, detail: "At the stop"),
                       "Departs now, live, At the stop")
        XCTAssertEqual(TransitItinerary.departureChipAccessibilityLabel(minutes: 1, detail: "8:02 PM"),
                       "Departs in 1 minute, live, 8:02 PM")
    }

    func testArrivalAddsTheWalksAfterTheLastRide() throws {
        var last = ride("2")
        last.arrivalISO = "2026-12-11T20:10:00Z"
        let legs: [DirectionsLeg] = [.walk(minutes: 4), .transit(last), .walk(minutes: 6)]
        let arrival = try XCTUnwrap(TransitItinerary.arrivalDate(legs: legs))
        XCTAssertEqual(arrival, Formatters.iso8601.date(from: "2026-12-11T20:16:00Z"))
        XCTAssertEqual(TransitItinerary.arrivalDate(legs: [.transit(last)]),
                       Formatters.iso8601.date(from: "2026-12-11T20:10:00Z"))
        XCTAssertNil(TransitItinerary.arrivalDate(legs: [.walk(minutes: 3), .transit(ride("2"))]))
        XCTAssertNil(TransitItinerary.arrivalDate(legs: [.walk(minutes: 3)]))
    }

    func testFareReadsUnitsAndNanos() {
        XCTAssertEqual(GoogleTransitService.fareText(currencyCode: "USD", units: "2", nanos: 900_000_000), "$2.90")
        XCTAssertEqual(GoogleTransitService.fareText(currencyCode: nil, units: "3", nanos: nil), "$3.00")
        XCTAssertEqual(GoogleTransitService.fareText(currencyCode: "EUR", units: "2", nanos: 500_000_000), "€2.50")
        XCTAssertEqual(GoogleTransitService.fareText(currencyCode: "USD", units: nil, nanos: 750_000_000), "$0.75")
        XCTAssertNil(GoogleTransitService.fareText(currencyCode: "USD", units: "abc", nanos: nil))
        XCTAssertEqual(GoogleTransitService.fareText(currencyCode: "JPY", units: "210", nanos: nil), "¥210")
        XCTAssertNil(GoogleTransitService.fareText(currencyCode: "USD", units: "abc", nanos: 900_000_000),
                     "unknown dollars aren't shown as just the cents")
    }

    // MARK: Google response

    /// Times Sq-42 St to Atlantic Av-Barclays Ctr on the 2, shaped like a real Routes response:
    /// the walks come as one step per instruction, and the line carries its agency and vehicle.
    func testGoogleResponseBecomesAnOrderedItineraryWithOperator() throws {
        let json = """
        {"routes":[{"duration":"1980s","distanceMeters":9800,
          "travelAdvisory":{"transitFare":{"currencyCode":"USD","units":"2","nanos":900000000}},
          "legs":[{"steps":[
            {"travelMode":"WALK","staticDuration":"95s"},
            {"travelMode":"WALK","staticDuration":"70s"},
            {"travelMode":"WALK","staticDuration":"20s"},
            {"travelMode":"TRANSIT","staticDuration":"1260s","transitDetails":{
              "headsign":"Flatbush Av-Brooklyn College","stopCount":9,
              "stopDetails":{
                "departureStop":{"name":"Times Sq-42 St","location":{"latLng":{"latitude":40.7553,"longitude":-73.9871}}},
                "departureTime":"2026-12-11T19:49:00Z",
                "arrivalStop":{"name":"Atlantic Av-Barclays Ctr","location":{"latLng":{"latitude":40.6843,"longitude":-73.9776}}},
                "arrivalTime":"2026-12-11T20:10:00Z"},
              "transitLine":{"name":"7 Avenue Express","nameShort":"2","color":"#ee352e",
                "agencies":[{"name":"MTA New York City Transit"}],
                "vehicle":{"type":"SUBWAY","name":{"text":"Subway"}}}}},
            {"travelMode":"WALK","staticDuration":"110s"},
            {"travelMode":"WALK","staticDuration":"200s"}
          ]}]}]}
        """
        let routes = try GoogleTransitService.routeOptions(fromResponse: Data(json.utf8))
        let route = try XCTUnwrap(routes.first)
        XCTAssertEqual(walkMinutes(route.transitLegs), [4, nil, 6])
        XCTAssertEqual(route.boardingWalkMinutes, 4)
        let step = try XCTUnwrap(route.transitSteps.first)
        XCTAssertEqual(step.agency, "MTA New York City Transit")
        XCTAssertEqual(step.vehicleName, "Subway")
        XCTAssertEqual(step.displayLine, "2")
        XCTAssertEqual(route.fare, "$2.90")
    }

    func testVoiceOverMinutesAreSingularForOne() {
        XCTAssertEqual(TransitItinerary.spokenMinutes(1), "1 minute")
        XCTAssertEqual(TransitItinerary.spokenMinutes(6), "6 minutes")
        XCTAssertEqual(TransitItinerary.spokenDepartures([0, 1, 12, 20]), "Departs now, then in 1 minute and 12 minutes")
        XCTAssertEqual(TransitItinerary.spokenDepartures([6]), "Departs in 6 minutes")
        XCTAssertEqual(TransitItinerary.spokenDepartures([]), "")
    }

    func testOldStyleResponseWithoutAgencyStillDecodes() throws {
        let json = """
        {"routes":[{"duration":"900s","legs":[{"steps":[
          {"travelMode":"TRANSIT","transitDetails":{"stopDetails":{"departureStop":{"name":"A"},"arrivalStop":{"name":"B"}},
            "transitLine":{"nameShort":"M15","vehicle":{"type":"BUS"}}}}]}]}]}
        """
        let route = try XCTUnwrap(GoogleTransitService.routeOptions(fromResponse: Data(json.utf8)).first)
        XCTAssertEqual(route.transitLegs.count, 1)
        XCTAssertNil(route.transitSteps.first?.agency)
        XCTAssertNil(route.transitSteps.first?.vehicleName)
    }

    #if DEBUG
    /// The recorded responses behind `-WaypointDebugTransitSheet` must keep decoding, or the
    /// debug sheet silently opens on nothing.
    func testDebugFixturesStillDecode() throws {
        for name in ["subway", "bus"] {
            XCTAssertNotNil(DebugTransitSheet.fixture(named: name, now: Date()), name)
        }
    }
    #endif
}

