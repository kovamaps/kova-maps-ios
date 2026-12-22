import CoreLocation
import Foundation
import OSLog

/// The venues the app maps inside, from the bundled list plus the `venues` table in Supabase.
///
/// The bundled list is what ships; the table is what grows. On launch the last downloaded copy
/// is used straight away, then the table is fetched once (plain REST with the public anon key,
/// so it works signed out) and merged over the bundled entries by short name. A venue added in
/// the dashboard reaches every phone without an app update.
@MainActor
@Observable
final class VenueDirectory {
    static let shared = VenueDirectory()

    private(set) var venues: [KnownVenue] = KnownVenue.bundled
    private var refreshed = false
    private var refreshing = false

    private init() {
        if let stored = Self.loadStored() { merge(stored.venues, disabled: stored.disabled) }
    }

    /// Fetches the table once per launch; the stored copy covers launches without a network.
    func refreshIfNeeded() async {
        guard !refreshed, !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        // Disabled rows are fetched too: they are the remote kill switch for a bundled venue.
        guard let base = SupabaseBackend.configuredProjectURL, let anonKey = SupabaseBackend.configuredAnonKey,
              let url = SupabaseBackend.restURL("venues?select=short_name,name,latitude,longitude,radius_m,kind,sources,enabled",
                                                base: base) else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        SupabaseBackend.applyPublicKey(anonKey, to: &request)
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                Logger.navigation.error("Venue list fetch got HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1, privacy: .public)")
                return
            }
            let rows = try JSONDecoder().decode([Row].self, from: data)
            let (remote, disabled) = Self.split(rows)
            refreshed = true
            merge(remote, disabled: disabled)
            Self.store(data)
            Logger.navigation.info("Venue list: \(remote.count, privacy: .public) from the table, \(self.venues.count, privacy: .public) in all")
        } catch {
            Logger.navigation.error("Venue list fetch failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Remote rows win over bundled ones with the same short name; the rest of the bundle stays.
    /// A short name the table marks disabled is dropped, bundled or not.
    private func merge(_ remote: [KnownVenue], disabled: Set<String>) {
        venues = Self.merged(remote, disabled: disabled)
    }

    nonisolated static func merged(_ remote: [KnownVenue], disabled: Set<String> = []) -> [KnownVenue] {
        var byShortName = Dictionary(KnownVenue.bundled.map { ($0.shortName, $0) }, uniquingKeysWith: { a, _ in a })
        for venue in remote {
            var venue = venue
            // An airport's bundled radius is checked against every terminal and gate in its
            // bundled cells (BundledAirportCoverageTests); an older table row mustn't shrink it.
            if venue.isAirport, let bundled = byShortName[venue.shortName], bundled.isAirport,
               CLLocation(latitude: bundled.center.latitude, longitude: bundled.center.longitude)
                .distance(from: CLLocation(latitude: venue.center.latitude, longitude: venue.center.longitude)) < 500 {
                venue = KnownVenue(name: venue.name, shortName: venue.shortName, center: bundled.center,
                                   radius: max(venue.radius, bundled.radius), kind: venue.kind,
                                   hasMapboxPlan: venue.hasMapboxPlan)
            }
            byShortName[venue.shortName] = venue
        }
        for shortName in disabled { byShortName[shortName] = nil }
        return Array(byShortName.values)
    }

    /// The enabled rows as venues, and the short names switched off. A disabled row counts
    /// even if the rest of it would not parse: switching a venue off must always work.
    nonisolated static func split(_ rows: [Row]) -> (venues: [KnownVenue], disabled: Set<String>) {
        let disabled = Set(rows.filter { $0.enabled == false }.map(\.short_name))
        return (rows.filter { $0.enabled != false }.compactMap(\.venue), disabled)
    }

    /// For tests: the venues a downloaded (or stored) table body produces.
    nonisolated static func merged(tableBody data: Data) throws -> [KnownVenue] {
        let (venues, disabled) = split(try JSONDecoder().decode([Row].self, from: data))
        return merged(venues, disabled: disabled)
    }

    struct Row: Decodable, Sendable {
        let short_name: String
        let name: String
        let latitude: Double
        let longitude: Double
        let radius_m: Double
        let kind: String
        /// Where the floor plan comes from: "mapbox", "osm" or both. Missing in copies saved
        /// by older builds.
        let sources: [String]?
        /// The kill switch. Missing (copies saved by older builds, which only held enabled
        /// rows) means enabled.
        let enabled: Bool?

        var venue: KnownVenue? {
            guard (-90...90).contains(latitude), (-180...180).contains(longitude), radius_m > 0 else { return nil }
            var venue = KnownVenue(name: name, shortName: short_name,
                                   center: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
                                   radius: radius_m, kind: KnownVenue.Kind(rawValue: kind) ?? .other)
            venue.hasMapboxPlan = sources.map { $0.contains("mapbox") }
            return venue
        }
    }

    private static var storeURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("venues.json")
    }

    private static func loadStored() -> (venues: [KnownVenue], disabled: Set<String>)? {
        guard let url = storeURL, let data = try? Data(contentsOf: url),
              let rows = try? JSONDecoder().decode([Row].self, from: data) else { return nil }
        return split(rows)
    }

    private static func store(_ data: Data) {
        guard let url = storeURL else { return }
        try? FileProtection.write(data, to: url)
    }
}
