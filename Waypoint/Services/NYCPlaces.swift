import Foundation
import MapKit
import SQLite3

struct NYCPlace: Identifiable, Sendable {
    let id: String
    let latitude, longitude: Double
    let borough, name, category: String
    let hours, phone, website, wheelchair: String?

    var subtitle: String { "\(category.capitalized) · \(borough)" }

    /// The stored `+1NNNNNNNNNN` laid out as Google writes international numbers: +1 718-513-2547.
    var displayPhone: String? {
        guard let phone else { return nil }
        let digits = Array(phone.filter(\.isNumber))
        guard phone.hasPrefix("+1"), digits.count == 11 else { return phone }
        return "+1 \(String(digits[1...3]))-\(String(digits[4...6]))-\(String(digits[7...]))"
    }

    @MainActor func result() -> SearchResult {
        let location = CLLocation(latitude: latitude, longitude: longitude)
        let item = MKMapItem(location: location, address: nil)
        item.name = name
        item.phoneNumber = phone
        item.url = website.flatMap(URL.init(string:))
        return SearchResult(mapItem: item, savedSubtitle: subtitle, nycPlace: self)
    }
}

/// Serialize short read-only searches away from UI isolation. Each query owns its handles.
actor NYCPlaces {
    static let shared = NYCPlaces()

    /// The OpenStreetMap snapshot's date, which `Scripts/nyc_places.py` stores as
    /// `PRAGMA user_version` in YYYYMMDD form. Read once; nil when the file or value is missing.
    nonisolated static let snapshotDate: Date? = {
        guard let path = Bundle.main.path(forResource: "NYCPlaces", ofType: "sqlite") else { return nil }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return snapshotDate(userVersion: Int(sqlite3_column_int(statement, 0)))
    }()

    nonisolated static func snapshotDate(userVersion value: Int) -> Date? {
        let components = DateComponents(year: value / 10000, month: value / 100 % 100, day: value % 100)
        guard (2000...2100).contains(components.year!), (1...12).contains(components.month!),
              (1...31).contains(components.day!) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.date(from: components)
    }

    /// "© OpenStreetMap contributors · ODbL · Dec 2026", the date coming from the data itself.
    nonisolated static var attribution: String {
        let credit = "© OpenStreetMap contributors · ODbL"
        guard let date = snapshotDate else { return credit }
        let month = date.formatted(Date.FormatStyle(timeZone: TimeZone(identifier: "UTC")!).month(.abbreviated).year())
        return "\(credit) · \(month)"
    }

    func search(_ query: String, near center: CLLocationCoordinate2D? = nil) -> [NYCPlace] {
        let words = query.prefix(96).split { !$0.isLetter && !$0.isNumber }
        guard words.joined().count >= 3, words.count <= 10, !Task.isCancelled,
              let path = Bundle.main.path(forResource: "NYCPlaces", ofType: "sqlite") else { return [] }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return [] }
        let sql = """
            SELECT source,lat,lon,borough,name,category,hours,phone,website,chair
            FROM places WHERE places MATCH ?1
            ORDER BY (name = ?2 COLLATE NOCASE OR iata = ?2 COLLATE NOCASE) DESC,
                (instr(lower(?2), lower(borough)) > 0) DESC,
                (lat-?3)*(lat-?3)+0.57*(lon-?4)*(lon-?4), source LIMIT 24
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let match = words.map { "\"\($0)\"*" }.joined(separator: " ")
        sqlite3_bind_text(statement, 1, match, -1, copy)
        sqlite3_bind_text(statement, 2, query, -1, copy)
        sqlite3_bind_double(statement, 3, center?.latitude ?? 40.74)
        sqlite3_bind_double(statement, 4, center?.longitude ?? -73.98)
        func string(_ column: Int32) -> String? {
            sqlite3_column_text(statement, column).map { String(cString: $0) }
        }
        var results: [NYCPlace] = []
        while !Task.isCancelled, results.count < 6, sqlite3_step(statement) == SQLITE_ROW {
            guard let id = string(0), let borough = string(3), let name = string(4),
                  let category = string(5) else { continue }
            let lat = sqlite3_column_double(statement, 1)
            let lon = sqlite3_column_double(statement, 2)
            // Suppress coincident copies only. Nearby branches may be separate shops.
            guard !results.contains(where: {
                $0.id == id || ($0.name == name && $0.category == category &&
                    $0.latitude == lat && $0.longitude == lon)
            }) else { continue }
            results.append(NYCPlace(id: id, latitude: lat, longitude: lon, borough: borough,
                                    name: name, category: category, hours: string(6), phone: string(7),
                                    website: string(8), wheelchair: string(9)))
        }
        return results
    }
}
