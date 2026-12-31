import CoreLocation
import MapKit

/// What the card says at each point of a transit trip, in the words Apple Maps' transit steps use
/// in iOS 27: walk to the station, board the train, exit at the stop, walk to the door. Worked out
/// from plain values so every step can be tested; what isn't known is left out, never guessed.
struct TransitGuidance: Equatable {
    enum Phase: Equatable { case walkToStop, board, ride, walkToDestination }

    let phase: Phase
    let title: String
    let detail: String?
    /// The change of trains after this ride: "Transfer to the L train".
    var transfer: String?

    /// Within this of the stop the rider is there: the walk is over and the train is next.
    static let atStopMetres = 45.0

    struct Leg {
        /// On board (or at the stop of) this ride; nil while walking.
        var ride: TransitStep?
        /// The next ride after this leg.
        var upcoming: TransitStep?
        /// To the end of the whole walk or ride, not of one walking instruction.
        var metresLeft: Double?
        var secondsLeft: Double?
        /// A ride not yet under way: still at its first stop, before its time.
        var isBeforeDeparture = false
        var stopsUntilExit: Int?
        var nextStop: String?
    }

    init(phase: Phase, title: String, detail: String?, transfer: String? = nil) {
        self.phase = phase
        self.title = title
        self.detail = detail
        self.transfer = transfer
    }

    init(leg: Leg, destinationName: String, usesMiles: Bool = Preferences.usesMiles()) {
        if let ride = leg.ride, !leg.isBeforeDeparture {
            self.init(phase: .ride, title: TransitItinerary.exitTitle(stop: ride.arrivalStop, vehicle: ride.vehicleNoun),
                      detail: Self.rideDetail(leg, ride: ride),
                      transfer: leg.upcoming.map { TransitItinerary.transferTitle(line: $0.displayLine, vehicle: $0.vehicleNoun) })
        } else if let next = leg.ride ?? leg.upcoming {
            if leg.ride != nil || (leg.metresLeft ?? .infinity) <= Self.atStopMetres {
                self.init(phase: .board, title: TransitItinerary.boardTitle(line: next.displayLine, vehicle: next.vehicleNoun),
                          detail: TransitItinerary.headsignText(next.headsign))
            } else {
                self.init(phase: .walkToStop, title: TransitItinerary.walkTitle(to: next),
                          detail: TransitItinerary.walkDetail(metres: leg.metresLeft, seconds: leg.secondsLeft, usesMiles: usesMiles))
            }
        } else {
            self.init(phase: .walkToDestination, title: TransitItinerary.walkTitle(toDestination: destinationName),
                      detail: TransitItinerary.walkDetail(metres: leg.metresLeft, seconds: leg.secondsLeft, usesMiles: usesMiles))
        }
    }

    private static func rideDetail(_ leg: Leg, ride: TransitStep) -> String? {
        if ride.numStops == 1 || (leg.stopsUntilExit ?? .max) <= 1 { return "Next stop" }
        let stops = leg.stopsUntilExit.map { "\($0) stops" }
        let next = leg.nextStop.map { "Next: \($0)" }
        let parts = [stops, next].compactMap { $0 }
        if !parts.isEmpty { return parts.joined(separator: " · ") }
        return ride.formattedArrivalTime.map { "Arrives \($0)" }
    }
}

/// How the map is framed on a transit trip: north up and flat, on what is left of the leg the
/// rider is on, so the stop they are heading for is always in view. It closes in as the stop does.
enum TransitLegFraming {
    /// Never closer than this across: the corner of the station, not one paving stone.
    static let smallestMetres = 260.0
    /// Room on each side for the name of a stop standing at the edge, as a share of the width.
    static let nameShare = 0.2
    /// The framing moves once what is left has shrunk to this share of it, not on every fix.
    static let refitShare = 0.7

    static func rect(ahead: [CLLocationCoordinate2D], from here: CLLocationCoordinate2D?) -> MKMapRect? {
        let points = (here.map { [$0] } ?? []) + ahead
        guard let first = points.first(where: CLLocationCoordinate2DIsValid) else { return nil }
        var rect = points.filter(CLLocationCoordinate2DIsValid).reduce(MKMapRect.null) {
            $0.union(MKMapRect(origin: MKMapPoint($1), size: MKMapSize(width: 0, height: 0)))
        }
        rect = rect.insetBy(dx: -rect.width * nameShare, dy: 0)
        let smallest = smallestMetres * MKMapPointsPerMeterAtLatitude(first.latitude)
        rect = rect.insetBy(dx: min(0, (rect.width - smallest) / 2), dy: min(0, (rect.height - smallest) / 2))
        return rect
    }

    /// How far off a bus on its way is still worth showing: further, and the stop shrinks to a dot.
    static let approachMetres = 1_800.0

    /// Where the next bus is, if it is near enough to frame with the rider. `buses` is soonest first.
    static func approaching(_ buses: [LiveBus], to here: CLLocationCoordinate2D?) -> CLLocationCoordinate2D? {
        guard let here, let next = buses.first?.coordinate,
              RadarGeometry.distance(from: here, to: next) <= approachMetres else { return nil }
        return next
    }

    /// Whether the map should move from the framing it has to the one wanted.
    static func needsFit(from shown: MKMapRect?, to wanted: MKMapRect) -> Bool {
        guard let shown else { return true }
        return !shown.insetBy(dx: -shown.width * 0.05, dy: -shown.height * 0.05).contains(wanted)
            || max(wanted.width, wanted.height) < max(shown.width, shown.height) * refitShare
    }
}
