import CarPlay
import MapKit

/// The car's search box: what to do with each edit the driver types on the car's keyboard.
///
/// CarPlay asks for results on every keystroke and hands over a completion handler each time.
/// Its contract is strict: every handler is called exactly once, on the main thread, and the
/// rows handed back must be ones it can draw. Build 82 started one MapKit search per keystroke
/// with no cancellation, answered stale ones with rows built afresh, and a car keyboard typing
/// an address (crash on a Nissan Versa, 2026-11) could have a dozen in flight at once.
///
/// Here each edit settles the handler before it at once (with the rows already showing), waits
/// a moment for typing to pause, and only then searches. A handler is never kept past the next
/// edit, never called twice, and never called after `cancel()`.
@MainActor
final class CarPlaySearch {
    typealias Lookup = @MainActor (String) async -> [MKMapItem]

    /// Fewest letters worth a search: one letter matches half the map.
    nonisolated static let minimumQueryLength = 2
    /// How long typing must pause before a search goes out.
    nonisolated static let defaultDebounce: Duration = .milliseconds(350)
    /// Rows offered. CarPlay limits list sizes (and limits them further while moving).
    nonisolated static let maximumRows = 12

    private let lookup: Lookup
    private let debounce: Duration
    private var pending: (([CPListItem]) -> Void)?
    private var task: Task<Void, Never>?
    /// The places behind the rows on show, in order.
    private(set) var results: [MKMapItem] = []
    /// How many searches actually went out; for tests.
    private(set) var lookupsStarted = 0

    init(debounce: Duration = CarPlaySearch.defaultDebounce, lookup: @escaping Lookup) {
        self.debounce = debounce
        self.lookup = lookup
    }

    /// The query as it will be searched, or nil when it is too short to search.
    nonisolated static func query(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= minimumQueryLength else { return nil }
        // A car keyboard's paste or dictation can be long; MapKit gains nothing past this.
        return String(trimmed.prefix(200))
    }

    func update(text: String, completion: @escaping ([CPListItem]) -> Void) {
        task?.cancel()
        task = nil
        // The previous edit's handler is answered now, with what is on show, so it is called
        // exactly once and before this one.
        settle()
        guard let query = Self.query(from: text) else {
            results = []
            completion([])
            return
        }
        pending = completion
        // The rows on show belong to the old text; the Search key must not pick from them.
        results = []
        let debounce = self.debounce
        task = Task { [weak self] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled, let self else { return }
            self.lookupsStarted += 1
            let found = await self.lookup(query)
            // A newer edit or a cancel already answered this handler.
            guard !Task.isCancelled else { return }
            self.results = Array(found.prefix(Self.maximumRows))
            self.settle()
        }
    }

    /// The driver left the search (picked a place, went back, or the car disconnected).
    func cancel() {
        task?.cancel()
        task = nil
        settle()
    }

    /// The place behind a row the driver picked.
    func place(for row: CPListItem) -> MKMapItem? {
        if let item = row.userInfo as? MKMapItem { return item }
        return results.first { $0.name == row.text }
    }

    private func settle() {
        guard let handler = pending else { return }
        pending = nil
        handler(results.map(Self.row))
    }

    nonisolated static func rowText(for item: MKMapItem) -> (text: String, detail: String?) {
        let name = item.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = item.placemark.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (name.flatMap { $0.isEmpty ? nil : $0 } ?? "Place",
                detail.flatMap { $0.isEmpty || $0 == name ? nil : String($0.prefix(120)) })
    }

    static func row(_ item: MKMapItem) -> CPListItem {
        let text = rowText(for: item)
        let row = CPListItem(text: text.text, detailText: text.detail)
        row.userInfo = item
        return row
    }

    /// MapKit's search, near the car.
    static func mapKitLookup(near location: @escaping @MainActor () -> CLLocation?) -> Lookup {
        { query in
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = query
            request.resultTypes = [.address, .pointOfInterest]
            if let location = location() {
                request.region = MKCoordinateRegion(center: location.coordinate,
                                                    latitudinalMeters: 30_000, longitudinalMeters: 30_000)
            }
            // Throttled, offline or no match: no rows, never a throw into CarPlay.
            return (try? await MKLocalSearch(request: request).start())?.mapItems ?? []
        }
    }
}
