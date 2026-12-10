import CoreLocation
import Testing
@testable import Waypoint

@MainActor
struct CategorySearchTests {
    private let center = CLLocationCoordinate2D(latitude: 40.7, longitude: -74)

    @MainActor private final class Requests {
        var pending: [String: CheckedContinuation<[DetailedPlace], any Error>] = [:]

        func search(_ types: [String], near coordinate: CLLocationCoordinate2D) async throws -> [DetailedPlace] {
            try await withCheckedThrowingContinuation { pending[types[0]] = $0 }
        }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(condition(), "Category search did not reach the expected state")
    }

    @Test func cancelledRequestCannotClearReplacementLoadingState() async throws {
        let requests = Requests()
        let model = SearchViewModel(categorySearch: { try await requests.search($0, near: $1) })
        model.browseCategory(title: "Coffee", symbol: "cup.and.saucer", includedTypes: ["cafe"], near: center)
        try await waitUntil { requests.pending["cafe"] != nil }
        model.browseCategory(title: "Parks", symbol: "tree", includedTypes: ["park"], near: center)
        try await waitUntil { requests.pending["park"] != nil }

        // Model a service that returns after cancellation instead of throwing immediately.
        requests.pending.removeValue(forKey: "cafe")?.resume(returning: [])
        try await Task.sleep(for: .milliseconds(50))
        #expect(model.isLoadingCategory)
        #expect(model.categoryErrorMessage == nil)
        #expect(model.activeCategory == "Parks")

        requests.pending.removeValue(forKey: "park")?.resume(returning: [])
        try await waitUntil { !model.isLoadingCategory }
        #expect(model.categoryErrorMessage == "No parks found within 30 miles.")
    }

    @Test func clearingBeforeTaskStartsDoesNotRestoreLoading() async throws {
        let requests = Requests()
        let model = SearchViewModel(categorySearch: { try await requests.search($0, near: $1) })
        model.browseCategory(title: "Coffee", symbol: "cup.and.saucer", includedTypes: ["cafe"], near: center)
        #expect(model.isLoadingCategory)
        model.clearCategory()
        try await Task.sleep(for: .milliseconds(50))
        #expect(!model.isLoadingCategory)
        #expect(model.activeCategory == nil)
        #expect(requests.pending.isEmpty)
    }

    @Test func retryClearsPreviousError() async throws {
        let requests = Requests()
        let model = SearchViewModel(categorySearch: { try await requests.search($0, near: $1) })
        model.browseCategory(title: "Coffee", symbol: "cup.and.saucer", includedTypes: ["cafe"], near: center)
        try await waitUntil { requests.pending["cafe"] != nil }
        requests.pending.removeValue(forKey: "cafe")?.resume(returning: [])
        try await waitUntil { !model.isLoadingCategory }
        #expect(model.categoryErrorMessage != nil)

        model.searchInCurrentRegion(center: center)
        #expect(model.categoryErrorMessage == nil)
        #expect(model.isLoadingCategory)
        try await waitUntil { requests.pending["cafe"] != nil }
        requests.pending.removeValue(forKey: "cafe")?.resume(returning: [])
        try await waitUntil { !model.isLoadingCategory }
    }
}
