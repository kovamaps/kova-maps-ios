import Foundation

/// MTA's equipment inventory is the join between equipment numbers and GTFS stations.
/// A single elevator may serve several station IDs in one complex.
struct ElevatorOutages {
    struct Equipment: Decodable {
        let equipmentno: String
        let elevatorsgtfsstopid: String?
    }

    struct Outage: Decodable {
        let equipment: String
        let equipmenttype: String
        let isupcomingoutage: String?
    }

    let stations: Set<String>
    let incomplete: Bool
    let expires: Date

    static func resolve(alerts: Data?, inventory: Data?, outages: Data?, served: Date?, now: Date) -> Self {
        var stations = Set<String>()
        var incomplete = false
        let decoder = JSONDecoder()
        let lifetime = MTARealtimeService.staleAfter
        var expires = now.addingTimeInterval(lifetime)
        if let alerts, let feed = try? decoder.decode(MTARealtimeService.AlertFeed.self, from: alerts),
           feed.isFresh(at: now), let timestamp = feed.header?.timestamp {
            expires = min(expires, Date(timeIntervalSince1970: Double(timestamp) + lifetime))
            for entity in feed.entity {
                if let alert = entity.alert { stations.formUnion(alert.outageStations(at: now)) }
            }
        } else {
            incomplete = true
        }
        // Unlike GTFS, the current outage list has no generation timestamp. Require
        // a recent HTTP response and the MTA's explicit current (N) flag.
        if let served, (-30...lifetime).contains(now.timeIntervalSince(served)),
           let inventory, let outages,
           let equipment = try? decoder.decode([Equipment].self, from: inventory), !equipment.isEmpty,
           let rows = try? decoder.decode([Outage].self, from: outages) {
            expires = min(expires, served.addingTimeInterval(lifetime))
            let index = Dictionary(grouping: equipment, by: \.equipmentno)
            for row in rows where row.equipmenttype == "EL" && row.isupcomingoutage != "Y" {
                guard row.isupcomingoutage == "N",
                      let matches = index[row.equipment] else {
                    incomplete = true
                    continue
                }
                let ids = matches.compactMap(\.elevatorsgtfsstopid)
                    .flatMap { $0.split(separator: "/") }
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                if ids.isEmpty { incomplete = true }
                stations.formUnion(ids)
            }
        } else {
            incomplete = true
        }
        return Self(stations: stations, incomplete: incomplete, expires: expires)
    }

    // Only the equipment-to-station mapping is static. Never reuse outage snapshots.
    actor InventoryCache {
        private var cached: (data: Data, expires: Date)?

        func read(now: Date, fetch: @Sendable () async -> Data?) async -> Data? {
            if let cached, now < cached.expires { return cached.data }
            guard let data = await fetch(),
                  let rows = try? JSONDecoder().decode([Equipment].self, from: data),
                  !rows.isEmpty else { return nil }
            cached = (data, now.addingTimeInterval(6 * 3600))
            return data
        }
    }

    private static let inventoryCache = InventoryCache()

    static func load() async -> Self {
        let base = "https://api-endpoint.mta.info/Dataservice/mtagtfsfeeds/nyct%2Fnyct_ene"
        async let alerts = MTARealtimeService.fetch(MTARealtimeService.alertsURL)
        async let inventory = inventoryCache.read(now: Date()) {
            await MTARealtimeService.fetch(URL(string: base + "_equipments.json")!)
        }
        async let current = currentOutages(URL(string: base + ".json")!)
        let (feed, equipment, response) = await (alerts, inventory, current)
        return resolve(alerts: feed, inventory: equipment, outages: response?.0, served: response?.1, now: Date())
    }

    private static func currentOutages(_ url: URL) async -> (Data, Date)? {
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let date = http.value(forHTTPHeaderField: "Date") else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        guard let served = formatter.date(from: date) else { return nil }
        return (data, served)
    }
}

struct ElevatorJourney {
    struct Stop: Hashable {
        let id: String
        let name: String
        let role: String
    }

    var stops: [Stop] = []
    var unresolved = false

    init(_ steps: [TransitStep]) {
        for (index, step) in steps.enumerated() where step.usesMTAData && step.vehicle == "SUBWAY" {
            guard let ids = MTASubwayData.connectionStations(line: step.displayLine, from: step.departureStop, to: step.arrivalStop) else {
                unresolved = true
                continue
            }
            stops.append(Stop(id: ids.boarding, name: step.departureStop, role: index == 0 ? "Board" : "Transfer"))
            stops.append(Stop(id: ids.exit, name: step.arrivalStop, role: index == steps.count - 1 ? "Exit" : "Transfer"))
        }
    }

    func warnings(_ stations: Set<String>) -> [String] {
        var seen = Set<String>()
        return stops.filter { stations.contains($0.id) }
            .map { "\($0.role) at \($0.name)" }.filter { seen.insert($0).inserted }
    }

    func avoids(_ stations: Set<String>) -> Bool {
        !unresolved && !stops.isEmpty && stations.isDisjoint(with: stops.map(\.id))
    }
}
