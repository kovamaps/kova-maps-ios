import CoreLocation
import XCTest
@testable import Waypoint

final class AppleMapItemResolverTests: XCTestCase {
    private let grandCentral = CLLocationCoordinate2D(latitude: 40.7527, longitude: -73.9772)

    private func offset(_ c: CLLocationCoordinate2D, metersNorth m: Double) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: c.latitude + m / 111_111, longitude: c.longitude)
    }

    func testPrefersNearestNameMatch() {
        let candidates: [AppleMapItemResolver.Candidate] = [
            .init(name: "Starbucks", coordinate: offset(grandCentral, metersNorth: 5)),
            .init(name: "Grand Central Oyster Bar", coordinate: offset(grandCentral, metersNorth: 80)),
            .init(name: "Grand Central Oyster Bar & Restaurant", coordinate: offset(grandCentral, metersNorth: 40)),
        ]
        XCTAssertEqual(AppleMapItemResolver.bestMatch(name: "Grand Central Oyster Bar", coordinate: grandCentral, among: candidates), 2)
    }

    func testRejectsFarNameMatch() {
        let candidates: [AppleMapItemResolver.Candidate] = [
            .init(name: "Shake Shack", coordinate: offset(grandCentral, metersNorth: 600)),
        ]
        XCTAssertNil(AppleMapItemResolver.bestMatch(name: "Shake Shack", coordinate: grandCentral, among: candidates))
    }

    func testUnnamedOnlyWhenOnTopOfPin() {
        let near: [AppleMapItemResolver.Candidate] = [.init(name: "Cafe X", coordinate: offset(grandCentral, metersNorth: 10))]
        let far: [AppleMapItemResolver.Candidate] = [.init(name: "Cafe X", coordinate: offset(grandCentral, metersNorth: 90))]
        XCTAssertEqual(AppleMapItemResolver.bestMatch(name: "Pret", coordinate: grandCentral, among: near), 0)
        XCTAssertNil(AppleMapItemResolver.bestMatch(name: "Pret", coordinate: grandCentral, among: far))
        XCTAssertNil(AppleMapItemResolver.bestMatch(name: "Pret", coordinate: grandCentral, among: []))
    }

    func testNormalization() {
        XCTAssertEqual(AppleMapItemResolver.normalized("The Campbell"), "campbell")
        XCTAssertEqual(AppleMapItemResolver.normalized("Café  Grumpy!"), "cafegrumpy")
        XCTAssertEqual(AppleMapItemResolver.normalized("Ben & Jerry's"), "benandjerrys")
    }
}
