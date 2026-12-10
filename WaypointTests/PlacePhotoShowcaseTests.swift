import XCTest

/// The place card's photo row must load photos as they come on screen, not all ten when the card
/// opens: each photo is a billed Google request. A plain `HStack` there built (and fetched) every
/// card at once; build 84's merge briefly brought that back.
final class PlacePhotoShowcaseTests: XCTestCase {
    func testPhotoShowcaseLoadsLazily() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../Waypoint/Views/PlaceDetail/PlaceDetailContent.swift").standardized
        let source = try String(contentsOf: file, encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "private func photoShowcase("), "photoShowcase moved or renamed")
        let rest = source[start.upperBound...]
        let end = rest.range(of: "\n    private func ")?.lowerBound
            ?? rest.range(of: "\n    @ViewBuilder")?.lowerBound ?? rest.endIndex
        let body = String(rest[..<end])
        XCTAssertTrue(body.contains("LazyHStack("), "photo cards must be built lazily, only as they're swiped to")
        XCTAssertNil(body.range(of: #"(?<!Lazy)HStack\("#, options: .regularExpression),
                     "an eager HStack loads all ten photos on open")
        XCTAssertTrue(body.contains("photos.prefix(10)"), "at most ten photo cards")
    }
}
