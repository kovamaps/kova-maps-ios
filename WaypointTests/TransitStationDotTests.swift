import CoreLocation
import XCTest
@testable import Waypoint

/// Beading a transit line is what makes the map readable, and it's built off a name join between
/// Google's stop names and the MTA's — so these use the real stop names from the trip in the
/// screenshots (Flushing Av to Fulton St on the J, then the A up Eighth Avenue).
@MainActor
final class TransitStationDotTests: XCTestCase {
    private func step(
        line: String,
        from: String,
        to: String
    ) -> TransitStep {
        TransitStep(
            lineName: line,
            lineShortName: line,
            vehicle: "SUBWAY",
            departureStop: from,
            arrivalStop: to,
            numStops: nil,
            headsign: nil,
            color: nil,
            departureCoordinate: CLLocationCoordinate2D(latitude: 40.7549, longitude: -73.9840)
        )
    }

    func testBeadsEveryStationOnTheRideNotJustTheEnds() {
        let dots = TransitStationDotBuilder.dots(
            steps: [step(line: "J", from: "Flushing Av", to: "Fulton St")],
            segments: [],
            fallbackStops: []
        )
        // The old drawing put two dots on this ride. Apple shows the whole chain.
        XCTAssertGreaterThan(dots.count, 5, "a multi-stop ride should bead every station")
        XCTAssertTrue(dots.contains { $0.name.contains("Marcy") })
    }

    /// The ends of a ride are where you actually do something, so they're the solid discs and
    /// everything ridden through is a hollow bead.
    func testOnlyTheEndsOfARideAreMajor() {
        let dots = TransitStationDotBuilder.dots(
            steps: [step(line: "J", from: "Flushing Av", to: "Fulton St")],
            segments: [],
            fallbackStops: []
        )
        XCTAssertEqual(dots.filter(\.isMajor).count, 2)
        XCTAssertTrue(dots.first?.isMajor == true)
        XCTAssertTrue(dots.last?.isMajor == true)
    }

    /// A transfer is the exit of one leg and the boarding of the next, so it should come out
    /// solid from both sides without being special-cased.
    func testATransferIsSolidOnBothLegs() {
        let dots = TransitStationDotBuilder.dots(
            steps: [
                step(line: "J", from: "Flushing Av", to: "Fulton St"),
                step(line: "A", from: "Fulton St", to: "125 St")
            ],
            segments: [],
            fallbackStops: []
        )
        let fulton = dots.filter { $0.name.contains("Fulton") }
        XCTAssertGreaterThanOrEqual(fulton.count, 1)
        XCTAssertTrue(fulton.allSatisfy(\.isMajor), "the transfer station must not be a pass-through bead")
    }

    /// Each leg carries its own service so the beads can be ringed in that line's colour — the
    /// thing that makes a two-line trip legible instead of one undifferentiated blue chain.
    func testEachLegKeepsItsOwnLine() {
        let dots = TransitStationDotBuilder.dots(
            steps: [
                step(line: "J", from: "Flushing Av", to: "Fulton St"),
                step(line: "A", from: "Fulton St", to: "125 St")
            ],
            segments: [],
            fallbackStops: []
        )
        XCTAssertEqual(Set(dots.compactMap(\.lineLabel)), ["J", "A"])
    }

    // MARK: Falling back

    /// A bus or another agency isn't in the bundle, so it keeps the two ends Google gave us
    /// rather than disappearing from the map entirely.
    func testUnresolvableLegStillGetsItsEnds() {
        let here = CLLocationCoordinate2D(latitude: 40.70, longitude: -73.95)
        let there = CLLocationCoordinate2D(latitude: 40.71, longitude: -73.94)
        let dots = TransitStationDotBuilder.dots(
            steps: [step(line: "B43", from: "Graham Av/Cook St", to: "Nowhere Terminal")],
            segments: [],
            fallbackStops: [
                NamedStop(name: "Graham Av/Cook St", coordinate: here),
                NamedStop(name: "Nowhere Terminal", coordinate: there)
            ]
        )
        XCTAssertEqual(dots.count, 2)
        XCTAssertTrue(dots.allSatisfy(\.isMajor))
        XCTAssertTrue(dots.allSatisfy { $0.lineLabel == nil })
    }

    func testAnUnresolvableLegWithNoStopsDrawsNothing() {
        let dots = TransitStationDotBuilder.dots(
            steps: [step(line: "B43", from: "Nowhere", to: "Elsewhere")],
            segments: [],
            fallbackStops: []
        )
        XCTAssertTrue(dots.isEmpty)
    }

    func testAnEmptyItineraryDrawsNothing() {
        XCTAssertTrue(TransitStationDotBuilder.dots(steps: [], segments: [], fallbackStops: []).isEmpty)
    }

    // MARK: The chain itself

    /// `rideStops` differs from `intermediateStops` by including the boarding station, which is
    /// the whole reason it exists — the map needs the line's first bead, the itinerary list
    /// doesn't.
    func testRideStopsIncludesBoardingWhereIntermediateStopsDoesNot() throws {
        let ride = try XCTUnwrap(MTASubwayData.rideStops(line: "J", from: "Flushing Av", to: "Fulton St"))
        let between = try XCTUnwrap(MTASubwayData.intermediateStops(line: "J", from: "Flushing Av", to: "Fulton St"))

        XCTAssertEqual(ride.count, between.count + 1)
        XCTAssertTrue(ride.first?.name.contains("Flushing") == true)
        XCTAssertEqual(ride.last?.name, "Fulton St")
    }

    func testRideStopsRefusesAnUnknownLine() {
        XCTAssertNil(MTASubwayData.rideStops(line: "Q999", from: "Nowhere", to: "Elsewhere"))
    }
}
