import XCTest
@testable import Waypoint

final class RequestSavingTests: XCTestCase {
    func testPhotoWidthsFallIntoThreeSizes() {
        XCTAssertEqual([200, 300, 400].map(GooglePlacesService.photoWidth), [400, 400, 400])
        XCTAssertEqual([500, 600, 700, 800].map(GooglePlacesService.photoWidth), [800, 800, 800, 800])
        XCTAssertEqual([900, 1000, 1600, 4000].map(GooglePlacesService.photoWidth), [1600, 1600, 1600, 1600])
        let url = GooglePlacesService(proxy: .test).photoURL(photoName: "places/a/photos/b", maxWidthPx: 300)
        XCTAssertEqual(url?.absoluteString, "https://test-ref.supabase.co/functions/v1/google/places/photo?name=places/a/photos/b&maxWidth=400")
    }

    func testCallersAskingAtOnceShareOneRequest() async throws {
        let inFlight = InFlight<Int>()
        let counter = Counter()
        async let a = inFlight.run("k") { try await Task.sleep(for: .milliseconds(80)); return await counter.next() }
        async let b = inFlight.run("k") { try await Task.sleep(for: .milliseconds(80)); return await counter.next() }
        async let other = inFlight.run("j") { await counter.next() }
        let got = try await [a, b, other]
        XCTAssertEqual(got[0], got[1])
        let total = await counter.value
        XCTAssertEqual(total, 2)
        // Nothing is kept afterwards: the next caller runs its own.
        let later = try await inFlight.run("k") { await counter.next() }
        XCTAssertEqual(later, 3)
    }
}

private actor Counter {
    private(set) var value = 0
    func next() -> Int { value += 1; return value }
}
