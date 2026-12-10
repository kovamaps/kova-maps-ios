import CoreLocation
import Foundation

/// "This store is on the wrong floor": a report about a place in a venue's directory, sent as
/// ordinary map-data feedback (`FeedbackKind.mapData`) through `FeedbackService`, so it shares the
/// feedback table's insert-only access, the offline queue, the cool-down and the remote switch.
///
/// Nothing in it is about the person: no location of theirs, no contact, only the venue, the
/// place as the app showed it (its name, floor and where it stands, which is public venue data)
/// and the source id, so whoever triages it can find the OpenStreetMap feature to fix.
enum IndoorPlaceReport {
    enum Issue: String, CaseIterable, Identifiable, Sendable {
        case wrongFloor = "Wrong floor"
        case wrongPosition = "In the wrong spot"
        case closed = "Closed or gone"
        case wrongName = "Wrong name"
        /// Not about a row: "Report a missing place".
        case missing = "Missing place"

        var id: String { rawValue }

        /// The issues a directory row offers.
        static let aboutAPlace: [Issue] = [.wrongFloor, .wrongPosition, .closed, .wrongName]
    }

    /// Marks these reports among the rest of the feedback table: `message like '[indoor]%'`.
    static let tag = "[indoor]"

    /// The report's text. Plain lines, one fact each, so they read in the dashboard and parse
    /// with a split on newlines.
    /// `missingName` is what the person typed for a missing place (`Issue.missing`).
    static func message(issue: Issue, venue: String, place: IndoorPOI?, floorLabel: String?,
                        missingName: String? = nil) -> String {
        var lines = ["\(tag) \(issue.rawValue) · \(venue)"]
        // One line whatever was pasted: the report is read by splitting on newlines.
        if let name = missingName?.components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces), !name.isEmpty {
            lines.append("missing: \(String(name.prefix(200)))")
        }
        if let place {
            lines.append("place: \(place.name)")
            lines.append("category: \(place.category.rawValue)")
            lines.append("floor shown: \(floorLabel ?? "none")" + (place.floorIsGuess ? " (guessed)" : ""))
            // A negative OSM id is no OSM node: a store point the bundle added from Overture
            // (`indoor_enrich.py` pass 4), whose cell carries its `ref:overture`.
            lines.append("source: \(place.id)" + (place.id.hasPrefix("osm:-") ? " (Overture store point)" : ""))
            // A place's own position (~1 m), never the reporter's.
            lines.append(String(format: "at: %.5f,%.5f", place.coordinate.latitude, place.coordinate.longitude))
        }
        return lines.joined(separator: "\n")
    }

    /// A report ready for `FeedbackService.submit`. Diagnostics carry the app build and device
    /// model only: `includeLocation` is always false here.
    static func report(issue: Issue, venue: String, place: IndoorPOI?, floorLabel: String?,
                       missingName: String? = nil, diagnostics: FeedbackDiagnostics?) -> FeedbackReport {
        FeedbackReport(kind: .mapData,
                       message: message(issue: issue, venue: venue, place: place, floorLabel: floorLabel,
                                        missingName: missingName),
                       contact: nil, diagnostics: diagnostics, screenshot: nil)
    }
}
