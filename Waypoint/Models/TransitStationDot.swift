import CoreLocation
import Foundation
import MapKit

/// One station bead on a transit route.
///
/// Apple threads a transit line with a dot at every station it calls at — solid at the ends of
/// each ride, small and hollow for the ones you pass through — and that beading is most of what
/// makes their transit map readable. Ours drew two dots per leg, both the same size and both
/// ringed in blue whatever line they were on, so a J ride and an A ride looked identical and the
/// stations in between simply weren't there.
struct TransitStationDot: Identifiable {
    let id = UUID()
    let name: String
    let coordinate: CLLocationCoordinate2D
    /// The service this stop is being used on — "J", "A" — so the bead can be ringed in that
    /// line's own published colour rather than a generic blue. Nil for anything the MTA bundle
    /// doesn't cover, which falls back to the route's tint.
    let lineLabel: String?
    /// What the rider does here. Apple draws each its own way: a ring where you board, a small
    /// white bead where the train only calls, a solid disc in the line's colour where you get off.
    let role: Role
    /// Which of the route's rides this stop belongs to (`RouteOption.transitSteps`).
    let rideIndex: Int

    enum Role: Equatable, Sendable { case board, passing, exit }

    /// Where you get on, off, or change, rather than ride through.
    var isMajor: Bool { role != .passing }
}

@MainActor
enum TransitStationDotBuilder {
    /// Beads a whole itinerary, leg by leg.
    ///
    /// The station chain comes from the bundled MTA patterns rather than from Google, because
    /// Google's transit response only ever names the two ends of a ride — it'll tell you the
    /// ride is fourteen stops but not which fourteen. `fallbackStops` is what gets drawn for a
    /// leg the bundle can't resolve (a bus, another agency): the two ends Google did give us,
    /// which is no worse than what was drawn before.
    static func dots(
        steps: [TransitStep],
        segments: [TransitSegment],
        fallbackStops: [NamedStop]
    ) -> [TransitStationDot] {
        guard !steps.isEmpty else { return [] }

        var dots: [TransitStationDot] = []
        var unresolved: [(index: Int, step: TransitStep)] = []

        for (stepIndex, step) in steps.enumerated() {
            guard step.usesMTAData, let chain = MTASubwayData.rideStops(
                line: step.displayLine,
                from: step.departureStop,
                to: step.arrivalStop
            ), chain.count >= 2 else {
                unresolved.append((stepIndex, step))
                continue
            }

            // The ride's own geometry, used to sanity-check the chain the names resolved to.
            let ridePoints = segments
                .first { $0.rideIndex == stepIndex }?
                .coordinates
                .map(MKMapPoint.init)

            // A name match alone can land on the wrong branch — "Rockaway Blvd" resolves on both
            // the Lefferts and Far Rockaway A patterns — so a stop is only beaded when its
            // published position also sits on the geometry Google actually returned for this
            // ride. If the whole chain fails that test the leg falls back to Google's two ends
            // rather than beading a route the train never took.
            let verified = chain.filter { stop in
                guard let ridePoints, !ridePoints.isEmpty else { return true }
                let point = MKMapPoint(stop.coordinate)
                return ridePoints.contains { point.distance(to: $0) < geometryTolerance }
            }
            guard verified.count >= 2 else {
                unresolved.append((stepIndex, step))
                continue
            }

            // An express runs through stations the bundled pattern calls at. When the provider
            // counts other stops than the pattern has, only the two ends are certain.
            let knowsStops = step.numStops == nil || step.numStops == chain.count - 1
            for (index, stop) in verified.enumerated() where knowsStops || index == 0 || index == verified.count - 1 {
                dots.append(
                    TransitStationDot(
                        name: step.stopName(stop.name),
                        coordinate: stop.coordinate,
                        lineLabel: step.displayLine,
                        // The ends of every ride. A transfer is the exit of one leg and the
                        // boarding of the next.
                        role: index == 0 ? .board : (index == verified.count - 1 ? .exit : .passing),
                        rideIndex: stepIndex
                    )
                )
            }
        }

        // Legs the bundle couldn't resolve keep the old two-dots-per-leg treatment, matched back
        // to Google's own stop list by name so they land in the right place.
        for (stepIndex, step) in unresolved {
            for (name, role) in [(step.departureStop, TransitStationDot.Role.board), (step.arrivalStop, .exit)] {
                guard let match = fallbackStops.first(where: { $0.name == name }) else { continue }
                dots.append(
                    TransitStationDot(
                        name: match.name,
                        coordinate: match.coordinate,
                        lineLabel: nil,
                        role: role,
                        rideIndex: stepIndex
                    )
                )
            }
        }

        return dots
    }

    /// The bundled shape is simplified to ~25m and a platform sits beside the track, so this has
    /// to be loose. It only needs to be tight enough to separate two branches, which diverge by
    /// far more than this the moment they split.
    private static let geometryTolerance: CLLocationDistance = 400
}
