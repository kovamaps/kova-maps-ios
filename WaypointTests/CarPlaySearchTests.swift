import CarPlay
import MapKit
import XCTest
@testable import Waypoint

/// The car keyboard's search keeps CarPlay's contract: each handler answered exactly once, on
/// the main thread, in order, and never with rows CarPlay cannot draw.
@MainActor
final class CarPlaySearchTests: XCTestCase {
    private func item(_ name: String?, lat: Double = 40.7, lon: Double = -74) -> MKMapItem {
        let item = MKMapItem(placemark: MKPlacemark(coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon)))
        item.name = name
        return item
    }

    /// Counts calls per handler and checks they come on the main thread.
    private final class Calls {
        var counts: [Int: Int] = [:]
        var rows: [Int: [CPListItem]] = [:]
        var order: [Int] = []
        func handler(_ id: Int) -> ([CPListItem]) -> Void {
            { [self] items in
                XCTAssertTrue(Thread.isMainThread)
                counts[id, default: 0] += 1
                rows[id] = items
                order.append(id)
            }
        }
    }

    private func settle(_ seconds: Double = 0.3) async {
        try? await Task.sleep(for: .seconds(seconds))
    }

    func testRapidTypingAnswersEveryHandlerOnceAndSearchesOnce() async {
        var queries: [String] = []
        let search = CarPlaySearch(debounce: .milliseconds(80)) { query in
            queries.append(query)
            return [self.item("Work")]
        }
        let calls = Calls()
        let typed = ["1", "12", "123", "123 ", "123 M", "123 Ma", "123 Mai", "123 Main", "123 Main St"]
        for (index, text) in typed.enumerated() { search.update(text: text, completion: calls.handler(index)) }
        await settle()
        for index in typed.indices { XCTAssertEqual(calls.counts[index], 1, "handler \(index)") }
        XCTAssertEqual(calls.order, Array(typed.indices))
        XCTAssertEqual(queries, ["123 Main St"])
        XCTAssertEqual(calls.rows[typed.count - 1]?.map(\.text), ["Work"])
    }

    func testSlowStaleSearchDoesNotAnswerTwiceOrOverwrite() async {
        let search = CarPlaySearch(debounce: .zero) { query in
            // The first query answers after the second.
            try? await Task.sleep(for: .milliseconds(query == "wo" ? 200 : 20))
            return [self.item(query)]
        }
        let calls = Calls()
        search.update(text: "wo", completion: calls.handler(0))
        try? await Task.sleep(for: .milliseconds(30))
        search.update(text: "work", completion: calls.handler(1))
        await settle(0.4)
        XCTAssertEqual(calls.counts[0], 1)
        XCTAssertEqual(calls.counts[1], 1)
        XCTAssertEqual(search.results.map(\.name), ["work"])
    }

    func testEmptyAndShortTextAnswerAtOnceWithNoRows() {
        let search = CarPlaySearch(debounce: .zero) { _ in XCTFail("no search"); return [] }
        let calls = Calls()
        search.update(text: "", completion: calls.handler(0))
        search.update(text: "   ", completion: calls.handler(1))
        search.update(text: "a", completion: calls.handler(2))
        XCTAssertEqual(calls.counts, [0: 1, 1: 1, 2: 1])
        XCTAssertEqual(calls.rows[2]?.count, 0)
    }

    func testNoResultsAndUnicode() async {
        let search = CarPlaySearch(debounce: .zero) { _ in [] }
        let calls = Calls()
        search.update(text: "Café Ñandú 東京 🚗", completion: calls.handler(0))
        await settle(0.1)
        XCTAssertEqual(calls.counts[0], 1)
        XCTAssertEqual(calls.rows[0]?.count, 0)
    }

    func testManyResultsAreCappedAndRowsAlwaysHaveText() async {
        let search = CarPlaySearch(debounce: .zero) { _ in
            (0..<100).map { self.item($0 % 3 == 0 ? nil : ($0 % 3 == 1 ? "  " : "Place \($0)")) }
        }
        let calls = Calls()
        search.update(text: "coffee", completion: calls.handler(0))
        await settle(0.1)
        let rows = calls.rows[0] ?? []
        XCTAssertEqual(rows.count, CarPlaySearch.maximumRows)
        XCTAssertLessThanOrEqual(rows.count, CPListTemplate.maximumItemCount)
        XCTAssertTrue(rows.allSatisfy { !($0.text ?? "").isEmpty })
        XCTAssertTrue(rows.allSatisfy { $0.userInfo is MKMapItem })
    }

    func testCancelAnswersPendingOnceAndLateResultIsDropped() async {
        let search = CarPlaySearch(debounce: .zero) { _ in
            try? await Task.sleep(for: .milliseconds(100))
            return [self.item("Late")]
        }
        let calls = Calls()
        search.update(text: "work", completion: calls.handler(0))
        try? await Task.sleep(for: .milliseconds(20))
        search.cancel()
        search.cancel()
        await settle(0.3)
        XCTAssertEqual(calls.counts[0], 1)
        XCTAssertTrue(search.results.isEmpty)
    }

    func testPickedRowFindsItsOwnPlace() async {
        let a = item("Starbucks", lat: 40.70), b = item("Starbucks", lat: 40.80)
        let search = CarPlaySearch(debounce: .zero) { _ in [a, b] }
        let calls = Calls()
        search.update(text: "starbucks", completion: calls.handler(0))
        await settle(0.1)
        let rows = calls.rows[0] ?? []
        XCTAssertTrue(search.place(for: rows[1]) === b)
    }

    func testQueryTrimsAndCaps() {
        XCTAssertNil(CarPlaySearch.query(from: " a "))
        XCTAssertEqual(CarPlaySearch.query(from: "  work  "), "work")
        XCTAssertEqual(CarPlaySearch.query(from: String(repeating: "x", count: 1_000))?.count, 200)
    }
}

final class CarPlayTemplateCompletionTests: XCTestCase {
    /// CarPlay may call a template completion off the main thread. The completions are built
    /// outside the main actor and hop to it, rather than trapping at Swift 6's isolation check.
    func testCompletionCalledOffMainRunsActionOnMain() {
        let ran = expectation(description: "action")
        nonisolated(unsafe) let completion = CarPlayTemplateResult.then("test") {
            XCTAssertTrue(Thread.isMainThread)
            ran.fulfill()
        }
        let dismissed = expectation(description: "dismiss")
        nonisolated(unsafe) let dismiss = CarPlayTemplateResult.afterDismiss { dismissed.fulfill() }
        DispatchQueue.global().async {
            completion(true, nil)
            dismiss(true)
        }
        wait(for: [ran, dismissed], timeout: 2)
    }
}

@MainActor
final class CarHandoffTests: XCTestCase {
    func testPostsNewPlacesAndCollapsesRepeats() {
        let handoff = CarHandoff()
        let work = CLLocationCoordinate2D(latitude: 41.82, longitude: -71.41)
        let now = Date()
        XCTAssertTrue(handoff.post(name: "Work", coordinate: work, now: now))
        // The card, then its Directions: one handoff.
        XCTAssertFalse(handoff.post(name: "Work", coordinate: work, now: now.addingTimeInterval(5)))
        XCTAssertEqual(handoff.latest?.sequence, 1)
        // Later, the same place again is news.
        XCTAssertTrue(handoff.post(name: "Work", coordinate: work, now: now.addingTimeInterval(600)))
        XCTAssertTrue(handoff.post(name: "Home", coordinate: CLLocationCoordinate2D(latitude: 41.9, longitude: -71.4), now: now.addingTimeInterval(601)))
        XCTAssertEqual(handoff.latest?.name, "Home")
        XCTAssertEqual(handoff.latest?.sequence, 3)
    }

    func testIgnoresNonPlaces() {
        let handoff = CarHandoff()
        XCTAssertFalse(handoff.post(name: "Dropped Pin", coordinate: CLLocationCoordinate2D(latitude: 41, longitude: -71)))
        XCTAssertFalse(handoff.post(name: "Unknown Location", coordinate: CLLocationCoordinate2D(latitude: 41, longitude: -71)))
        XCTAssertFalse(handoff.post(name: "X", coordinate: CLLocationCoordinate2D(latitude: 0, longitude: 0)))
        XCTAssertFalse(handoff.post(name: "X", coordinate: kCLLocationCoordinate2DInvalid))
        XCTAssertNil(handoff.latest)
    }
}
