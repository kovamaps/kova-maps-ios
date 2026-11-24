import CoreLocation
import Foundation
import Testing
@testable import Waypoint

struct OfflineMapsTests {
    @Test func paddingAddsFiveKilometersOnEverySide() {
        let bounds = OfflineMapBounds(south: 40, west: -74, north: 41, east: -73)
        let padded = bounds.padded()
        #expect(abs(padded.widthKilometers - bounds.widthKilometers - 10) < 0.01)
        #expect(abs(padded.heightKilometers - bounds.heightKilometers - 10) < 0.01)
    }

    @Test func largeAreasAreCappedAndSmallAreasPreserved() {
        let huge = OfflineMapBounds(south: -80, west: -170, north: 80, east: 170).clamped
        #expect(huge.widthKilometers <= 150.001)
        #expect(huge.heightKilometers <= 150.001)
        let small = OfflineMapBounds(south: 40, west: -74, north: 40.1, east: -73.9)
        #expect(abs(small.clamped.widthKilometers - small.widthKilometers) < 0.001)
        let polar = OfflineMapBounds(south: 85, west: -170, north: 90, east: 170).clamped
        #expect(polar.widthKilometers <= 150.001)
        #expect(polar.north <= 85)
    }

    @Test func dateLineUsesShortBounds() throws {
        let bounds = try #require(OfflineMapBounds.enclosing([
            .init(latitude: 0, longitude: 179.9), .init(latitude: 0.1, longitude: -179.9)]))
        #expect(bounds.widthKilometers < 25)
        #expect(bounds.contains(.init(latitude: 0.05, longitude: -180)))
        #expect(!bounds.contains(.init(latitude: 0.05, longitude: 0)))
    }

    @Test func zoomRangeIncludesStreetDetail() {
        #expect(OfflineMapsService.zoomRange == 6...16)
    }

    @Test func metadataRoundTrip() throws {
        let original = OfflineMapMetadata(name: "Driver’s trip", bounds: .init(south: 40, west: -74, north: 41, east: -73))
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(original))
        let data = try JSONSerialization.data(withJSONObject: json)
        #expect(try JSONDecoder().decode(OfflineMapMetadata.self, from: data) == original)
    }
}
