import Foundation
import Observation

struct PlaceCollection: Codable, Identifiable {
    let id: UUID
    var name: String
    var places: [FavoritePlace]

    /// The saved entry `place` is, by the rule a place card's star uses
    /// (`PlaceIdentity.starMatch`, best match first). So a place saved from a map tap (no
    /// subtitle) shows as included when it is opened again from Search, not as a second copy.
    func member(_ place: FavoritePlace) -> FavoritePlace? {
        let target = place.identity
        return places
            .compactMap { saved in saved.identity.starMatch(for: target).map { (saved, $0) } }
            .min { $0.1 < $1.1 }?.0
    }
}

extension FavoritePlace {
    /// Independent snapshot. A collection never owns a favorite's role or customizations.
    init(collectionPlace result: SearchResult) {
        self.init(id: UUID(), title: result.title, subtitle: result.subtitle,
                  latitude: result.coordinate.latitude, longitude: result.coordinate.longitude,
                  isAddress: result.isAddress ? true : nil, address: result.isAddress ? result.addressLine : nil,
                  isBikeStation: result.isBikeStation ? true : nil,
                  isFacility: result.isFacility ? true : nil)
    }
}

/// One sheet, pinned to the account session in which it opened. Stored in this device's
/// `UserDefaults` for the guest and for each account alike (never iCloud key-value storage,
/// never the server sync), under the scope's own key. Signing out hides an account's lists
/// until it signs in again here; deleting the account from this device erases them
/// (`SyncCoordinator.deleteAccount`).
@MainActor @Observable
final class PlaceCollections: Identifiable {
    static let key = "waypoint.placeCollections.v1"
    /// Longer names are cut: a pasted paragraph would swamp every row and title.
    static let maxNameLength = 60
    private let defaults: UserDefaults
    private let storageKey: String
    private let generation = AccountSession.generation
    private var original: Data?
    private(set) var lists: [PlaceCollection] = []
    private(set) var unavailable = false
    var isCurrent: Bool { generation == AccountSession.generation }

    init(scope: UserDataScope, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        storageKey = scope.key(Self.key)
        original = defaults.data(forKey: storageKey)
        if let original {
            do { lists = try JSONDecoder().decode([PlaceCollection].self, from: original) }
            catch { unavailable = true }
        } else if defaults.object(forKey: storageKey) != nil {
            unavailable = true
        }
    }

    /// `name` as it would be saved: trimmed and at most `maxNameLength` characters.
    static func cleaned(_ name: String) -> String {
        String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxNameLength))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func validName(_ name: String, except id: UUID? = nil) -> Bool {
        let trimmed = Self.cleaned(name)
        return !trimmed.isEmpty && !lists.contains {
            $0.id != id && $0.name.localizedCaseInsensitiveCompare(trimmed) == .orderedSame
        }
    }

    func saveName(_ name: String, id: UUID? = nil, including place: FavoritePlace? = nil) {
        guard validName(name, except: id) else { return }
        let trimmed = Self.cleaned(name)
        var next = lists
        if let id {
            guard let index = next.firstIndex(where: { $0.id == id }) else { return }
            next[index].name = trimmed
        } else {
            next.append(PlaceCollection(id: UUID(), name: trimmed, places: place.map { [$0] } ?? []))
        }
        commit(next)
    }

    func delete(_ id: UUID) {
        commit(lists.filter { $0.id != id })
    }

    func set(_ place: FavoritePlace, in id: UUID, included: Bool) {
        var next = lists
        guard let index = next.firstIndex(where: { $0.id == id }) else { return }
        if included {
            guard next[index].member(place) == nil else { return }
            next[index].places.append(place)
        } else {
            next[index].places.removeAll { $0.id == place.id }
        }
        commit(next)
    }

    private func commit(_ next: [PlaceCollection]) {
        // Never overwrite unreadable data, another window's edit or a deleted account.
        guard isCurrent, !unavailable, defaults.data(forKey: storageKey) == original,
              let data = try? JSONEncoder().encode(next) else {
            unavailable = true
            return
        }
        defaults.set(data, forKey: storageKey)
        original = data
        lists = next
    }
}
