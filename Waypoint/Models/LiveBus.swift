import CoreLocation
import Foundation

/// A bus where the operator last saw it. Never moved on by guesswork: it is drawn gliding up to its
/// latest report and waits there for the next.
struct LiveBus: Identifiable, Equatable {
    /// The operator's own number for the vehicle, the same from one report to the next.
    let id: String
    let coordinate: CLLocationCoordinate2D
    /// Clockwise from north; nil when it wasn't given.
    let heading: Double?
    let recordedAt: Date

    /// Buses report about every 30 s and are asked for as often. Two minutes is a few reports
    /// missed: past it the bus is somewhere else.
    static let staleAfter: TimeInterval = 120

    func isFresh(at now: Date) -> Bool {
        let age = now.timeIntervalSince(recordedAt)
        // A report from the future is a clock gone wrong; a few seconds is only two clocks.
        return age <= Self.staleAfter && age >= -60
    }

    var isPlaced: Bool {
        CLLocationCoordinate2DIsValid(coordinate) && !(coordinate.latitude == 0 && coordinate.longitude == 0)
    }

    static func compass(fromEast degrees: Double) -> Double {
        let turned = (90 - degrees).truncatingRemainder(dividingBy: 360)
        return turned < 0 ? turned + 360 : turned
    }

    static func == (a: Self, b: Self) -> Bool {
        a.id == b.id && a.recordedAt == b.recordedAt && a.heading == b.heading
            && a.coordinate.latitude == b.coordinate.latitude && a.coordinate.longitude == b.coordinate.longitude
    }
}

/// The buses as the map draws them.
struct LiveBusContent: Equatable {
    var buses: [LiveBus] = []
    /// "RRGGBB", the ride's own colour on the map.
    var color = ""
    /// The ride's line on the map, which a bus is slid along where it is on it.
    var ridePath: [CLLocationCoordinate2D] = []
    var rideID: UUID?

    static func == (a: Self, b: Self) -> Bool { a.buses == b.buses && a.color == b.color && a.rideID == b.rideID }
}

/// How a bus gets from one report to the next on the map.
struct LiveBusGlide {
    /// Quick enough to be there well before the next report, slow enough to read as driving.
    static let seconds = 9.0
    /// Further than a bus goes between reports: it is a correction, not a drive, and it jumps.
    static let longestMetres = 900.0
    /// How far off the ride's line a report may be and still be a bus on that street.
    static let snapMetres = 35.0

    let from: CLLocationCoordinate2D
    let to: CLLocationCoordinate2D
    /// Where along the ride's line it starts and ends, when both are on it and it goes forwards.
    /// Only the rider's stretch is known: a bus on its way to the stop goes in a straight line.
    private let along: ClosedRange<Double>?
    private let path: TransitPath

    init(from: CLLocationCoordinate2D, to: CLLocationCoordinate2D, path: TransitPath) {
        self.from = from
        self.to = to
        self.path = path
        if let a = path.nearest(to: from), let b = path.nearest(to: to), a.offset <= Self.snapMetres, b.offset <= Self.snapMetres,
           // Before the first stop everything is nearest the line's very end.
           a.along > 0, a.along < b.along, b.along - a.along <= Self.longestMetres {
            along = a.along...b.along
        } else {
            along = nil
        }
    }

    var isJump: Bool { along == nil && TransitPath([from, to]).length > Self.longestMetres }

    /// `share` from 0 to 1 of the time.
    func place(at share: Double) -> CLLocationCoordinate2D {
        guard share < 1, !isJump else { return to }
        let t = max(0, share), eased = t * t * (3 - 2 * t)
        if let along {
            // Ends on the report itself, not on the line beside it.
            guard let on = path.point(at: along.lowerBound + (along.upperBound - along.lowerBound) * eased),
                  let start = path.point(at: along.lowerBound), let end = path.point(at: along.upperBound) else { return to }
            return CLLocationCoordinate2D(
                latitude: on.latitude + (from.latitude - start.latitude) * (1 - eased) + (to.latitude - end.latitude) * eased,
                longitude: on.longitude + (from.longitude - start.longitude) * (1 - eased) + (to.longitude - end.longitude) * eased)
        }
        return CLLocationCoordinate2D(latitude: from.latitude + (to.latitude - from.latitude) * eased,
                                      longitude: from.longitude + (to.longitude - from.longitude) * eased)
    }
}
