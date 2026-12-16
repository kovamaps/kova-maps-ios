import Foundation

/// The inventory lists the entire complex's station IDs, even for a lift serving just one line.
struct ElevatorOutages {
    struct Equipment: Decodable {
        let equipmentno: String
        let elevatorsgtfsstopid: String?
        let linesservedbyelevator: String?
        let redundant: Int?
    }

    struct Outage: Decodable {
        let equipment: String
        let equipmenttype: String
        let isupcomingoutage: String?
    }

    let linesByStation: [String: Set<String>]
    let incomplete: Bool
    let expires: Date

    // Allow a missed five-minute refresh without extending the lifetime of the original response.
    static let refreshInterval: TimeInterval = 5 * 60
    static let lifetime = 2 * refreshInterval
    static let maximumClockSkew: TimeInterval = 5 * 60

    static func resolve(inventory: Data, outages: Data, served: Date, now: Date) -> Self? {
        // The equipment feed has no generation timestamp. Use its own HTTP Date, independently
        // of the subway service alerts and their active periods on the itinerary sheet.
        let decoder = JSONDecoder()
        let expires = min(served, now).addingTimeInterval(lifetime)
        // A phone clock a few minutes behind the server's is common; only a Date further ahead
        // than that is treated as nonsense.
        guard served.timeIntervalSince(now) <= maximumClockSkew, now < expires,
              let equipment = try? decoder.decode([Equipment].self, from: inventory), !equipment.isEmpty,
              let rows = try? decoder.decode([Outage].self, from: outages) else { return nil }

        let index = Dictionary(grouping: equipment, by: \.equipmentno)
        var linesByStation: [String: Set<String>] = [:]
        var incomplete = false
        for row in rows where row.equipmenttype == "EL" && row.isupcomingoutage != "Y" {
            guard row.isupcomingoutage == "N", let matches = index[row.equipment] else {
                incomplete = true
                continue
            }
            for lift in matches where lift.redundant != 1 {
                let ids = tokens(lift.elevatorsgtfsstopid)
                let lines = tokens(lift.linesservedbyelevator)
                guard lift.redundant == 0, !ids.isEmpty, !lines.isEmpty else {
                    incomplete = true
                    continue
                }
                for id in ids { linesByStation[id, default: []].formUnion(lines) }
            }
        }
        return Self(linesByStation: linesByStation, incomplete: incomplete, expires: expires)
    }

    private static func tokens(_ field: String?) -> [String] {
        (field ?? "").split(separator: "/")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() }
            .filter { !$0.isEmpty }
    }

    func affects(_ stop: ElevatorJourney.Stop) -> Bool {
        linesByStation[stop.id]?.contains(stop.line) == true
    }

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

    static func load() async -> Self? {
        let base = "https://api-endpoint.mta.info/Dataservice/mtagtfsfeeds/nyct%2Fnyct_ene"
        async let inventory = inventoryCache.read(now: Date()) {
            await MTARealtimeService.fetch(URL(string: base + "_equipments.json")!)
        }
        async let current = currentOutages(URL(string: base + ".json")!)
        guard let equipment = await inventory, let (outages, served) = await current else { return nil }
        return resolve(inventory: equipment, outages: outages, served: served, now: Date())
    }

    private static let httpDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        return formatter
    }()

    static func currentOutages(
        _ url: URL,
        fetch: @Sendable (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) }
    ) async -> (Data, Date)? {
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        guard let (data, response) = try? await fetch(request),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let date = http.value(forHTTPHeaderField: "Date"),
              let served = httpDate.date(from: date) else { return nil }
        return (data, served)
    }
}

struct ElevatorJourney {
    struct Stop: Hashable {
        let id: String
        let line: String
        let name: String
        let role: String
    }

    var stops: [Stop] = []
    var unresolved = false

    init(_ steps: [TransitStep]) {
        for (index, step) in steps.enumerated() where step.usesMTAData {
            let vehicle = step.vehicle.uppercased()
            guard vehicle.contains("SUBWAY") || vehicle.contains("METRO") else { continue }
            guard let route = MTASubwayData.routeID(for: step.displayLine),
                  let ids = MTASubwayData.connectionStations(line: route, from: step.departureStop, to: step.arrivalStop) else {
                unresolved = true
                continue
            }
            // Equipment uses S for the shuttles, SIR for Staten Island and base letters for express trains.
            let line = switch route {
            case "GS", "FS", "H": "S"
            case "SI": "SIR"
            default: MTARealtimeService.baseRoute(route)
            }
            stops.append(Stop(id: ids.boarding, line: line, name: step.departureStop, role: index == 0 ? "Board" : "Transfer"))
            stops.append(Stop(id: ids.exit, line: line, name: step.arrivalStop, role: index == steps.count - 1 ? "Exit" : "Transfer"))
        }
    }

    func warnings(_ outages: ElevatorOutages) -> [String] {
        var seen = Set<String>()
        return stops.filter(outages.affects)
            .map { "\($0.role) at \($0.name)" }.filter { seen.insert($0).inserted }
    }

    func avoids(_ outages: ElevatorOutages) -> Bool {
        !outages.incomplete && !unresolved && !stops.isEmpty && !stops.contains(where: outages.affects)
    }
}
