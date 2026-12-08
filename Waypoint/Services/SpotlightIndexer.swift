import CoreLocation
import CoreSpotlight
import Foundation
import MapKit
import OSLog
import os

/// Publishes saved places to system search.
///
/// Apple Maps surfaces your favourites in Spotlight; without this, anything saved in Waypoint was
/// invisible the moment you left the app. Only favourites are indexed — recents are noisy, change
/// constantly, and would fill Spotlight with places you looked at once.
///
/// Every update replaces the whole domain (clear, then index), and updates run one at a time,
/// each to completion, newest last: a clear never runs between another update's check and its
/// index, and an update asked for while one is running replaces any other still waiting. So
/// after a sign-out, the last thing to reach system search is the guest's list, never the
/// outgoing account's, however late that account's callbacks come back.
enum SpotlightIndexer {
    static let domain = "com.danielguzman.waypoint.favorites"

    /// What the indexer needs from Core Spotlight (a stub in tests, to hold callbacks open).
    protocol Index: Sendable {
        func deleteDomain(_ domain: String, completion: @escaping @Sendable (Error?) -> Void)
        func index(_ items: [CSSearchableItem], completion: @escaping @Sendable (Error?) -> Void)
    }

    struct SystemIndex: Index {
        func deleteDomain(_ domain: String, completion: @escaping @Sendable (Error?) -> Void) {
            CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: [domain], completionHandler: completion)
        }

        func index(_ items: [CSSearchableItem], completion: @escaping @Sendable (Error?) -> Void) {
            CSSearchableIndex.default().indexSearchableItems(items, completionHandler: completion)
        }
    }

    static let shared = Serial(index: SystemIndex())

    static func index(_ favorites: [FavoritePlace]) {
        shared.replace(with: items(for: favorites))
    }

    static func items(for favorites: [FavoritePlace]) -> [CSSearchableItem] {
        favorites.map { favorite -> CSSearchableItem in
            let attributes = CSSearchableItemAttributeSet(contentType: .content)
            attributes.title = favorite.displayTitle
            attributes.contentDescription = favorite.subtitle
            // Lets Spotlight offer directions straight from the result.
            attributes.latitude = NSNumber(value: favorite.latitude)
            attributes.longitude = NSNumber(value: favorite.longitude)
            attributes.supportsNavigation = NSNumber(value: true)
            attributes.keywords = ["map", "place", "waypoint", favorite.title]

            return CSSearchableItem(
                uniqueIdentifier: favorite.id.uuidString,
                domainIdentifier: domain,
                attributeSet: attributes
            )
        }
    }

    /// One replacement at a time; the newest request waits for the one running, and any older
    /// waiting request is dropped unrun.
    final class Serial: Sendable {
        /// CSSearchableItem isn't Sendable; a batch is built once, never changed, and only handed
        /// to Core Spotlight.
        private struct Batch: @unchecked Sendable {
            let items: [CSSearchableItem]
        }

        private struct State: Sendable {
            var running = false
            var waiting: Batch?
        }

        private let index: any Index
        private let state = OSAllocatedUnfairLock(initialState: State())

        init(index: any Index) {
            self.index = index
        }

        func replace(with items: [CSSearchableItem]) {
            let batch = Batch(items: items)
            let start = state.withLock { state -> Bool in
                state.waiting = batch
                guard !state.running else { return false }
                state.running = true
                return true
            }
            if start { runNext() }
        }

        /// Whether an update is running or waiting (tests).
        var isIdle: Bool { state.withLock { !$0.running && $0.waiting == nil } }

        private func runNext() {
            let next = state.withLock { state -> Batch? in
                defer { state.waiting = nil }
                if state.waiting == nil { state.running = false }
                return state.waiting
            }
            guard let next else { return }
            index.deleteDomain(SpotlightIndexer.domain) { [self] error in
                if let error {
                    Logger.places.error("Spotlight clear failed: \(error.localizedDescription)")
                }
                // A newer list arrived during the clear: this one is already out of date, and
                // the newer one clears again before it indexes.
                let superseded = state.withLock { $0.waiting != nil }
                guard !superseded, error == nil, !next.items.isEmpty else { return runNext() }
                index.index(next.items) { [self] error in
                    if let error {
                        Logger.places.error("Spotlight index failed: \(error.localizedDescription)")
                    }
                    runNext()
                }
            }
        }
    }
}
