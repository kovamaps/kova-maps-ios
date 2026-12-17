import Foundation
import Testing
@testable import Waypoint

/// `FeatureFlags.liveETA`: Live Share ETA is on in Debug builds and off in Release until its
/// backend (kova-web #52: the `create_eta`/`update_eta` RPCs, the `eta_shares` table and the
/// eta.html viewer) is deployed. Release can't be built into a test run, so its behaviour is
/// checked through the same switch the flag drives (`enabled: false`), which a Release build
/// is fixed to.
@MainActor
struct LiveETAFlagTests {
    @MainActor private final class Backend: ETABackend {
        var creates = 0
        var updates: [Date?] = []

        func createETA(owner: UUID, arrival: Date) async throws -> ETACreation {
            creates += 1
            return .init(id: UUID(), token: String(repeating: "c", count: 64), expires_at: arrival.addingTimeInterval(3600))
        }

        func updateETA(owner: UUID, update: ETAUpdate) async throws -> Bool {
            updates.append(update.arrival)
            return true
        }
    }

    private func defaults() -> UserDefaults {
        let name = "LiveETAFlagTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func theFlagIsOnInDebugBuildsOnly() {
        #if DEBUG
        #expect(FeatureFlags.liveETA)
        #else
        #expect(!FeatureFlags.liveETA)
        #endif
        #expect(LiveETA.shared.enabled == FeatureFlags.liveETA)
    }

    @Test func offItNeverCreatesALink() async {
        let backend = Backend(), owner = UUID()
        let service = LiveETA(backend: backend, defaults: defaults(), enabled: false) { owner }
        service.start { Date().addingTimeInterval(900) }
        await service.waitForRequests()
        service.resume()
        await service.beforeSignOut()
        #expect(backend.creates == 0)
        #expect(backend.updates.isEmpty)
        #expect(!service.sharing)
        #expect(service.link == nil)
        #expect(!service.failed)
    }

    @Test func offAStoredStopIsNotSentToTheMissingRPC() async {
        let backend = Backend(), owner = UUID(), store = defaults()
        let on = LiveETA(backend: backend, defaults: store) { owner }
        on.start { Date().addingTimeInterval(900) }
        await on.waitForRequests()
        #expect(backend.creates == 1)
        // A Debug install that left a link behind, then a Release build over it.
        let off = LiveETA(backend: backend, defaults: store, enabled: false) { owner }
        off.resume()
        off.stop()
        await off.beforeSignOut()
        #expect(backend.updates.isEmpty)
        #expect(!off.sharing)
    }

    @Test func onItStillCreatesALink() async {
        let backend = Backend(), owner = UUID()
        let service = LiveETA(backend: backend, defaults: defaults(), enabled: true) { owner }
        service.start { Date().addingTimeInterval(900) }
        await service.waitForRequests()
        #expect(backend.creates == 1)
        #expect(service.link != nil)
        service.stop()
        await service.waitForRequests()
        #expect(backend.updates == [nil])
    }
}
