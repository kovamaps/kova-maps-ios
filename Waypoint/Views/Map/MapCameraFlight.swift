import CoreLocation
import MapKit
import SwiftUI

/// One request to fly the camera somewhere, plus the camera it should come to rest at.
///
/// Apple never cuts from one place to another. It lifts the camera, carries it over the ground,
/// and sets it back down on the target, and the size of that arc is tied to how far it had to
/// travel. The arc isn't decoration: a cut reads as a teleport and tells you nothing, whereas
/// watching the ground move underneath you is what says *where the new place is* relative to
/// where you were just looking. It's the single most recognisable thing about Apple's map.
struct MapCameraFlight: Equatable {
    /// Bumped on every request. The animator compares its trigger by value, so without a token
    /// that always changes, tapping the same place twice — or re-selecting it after panning
    /// away — would compare equal to the last flight and simply not fire.
    let token: Int
    let coordinate: CLLocationCoordinate2D
    /// Camera height to settle at, in metres.
    let distance: Double
    let pitch: Double
    /// Heading to settle at. Place flights straighten to north the way Apple does; the
    /// navigation flight turns to face down the road instead.
    let heading: CLLocationDirection
    /// Seconds in the air. Worked out once, by whoever asks for the flight, so the map and the
    /// screen waiting for it to land agree on when that is.
    let duration: Double

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.token == rhs.token }
}

/// The camera on screen this frame, written as the map moves. Not observable on purpose: read
/// from a view's `body` it would redraw the whole screen sixty times a second.
@MainActor
final class MovingMapCamera {
    var camera: MapCamera?
}

/// Gestures that moved the map so far. Read only by the views that let go of something then
/// (Look Around): in the screen's own state, each pan would redraw the whole screen.
@Observable
@MainActor
final class MapPans {
    var count = 0
}

/// How far past its limits a dragged card gives: less and less the harder it is pulled.
enum RubberBand {
    static let reach: CGFloat = 36

    /// `height` inside `range`, or up to `reach` points past either end.
    static func height(_ height: CGFloat, in range: ClosedRange<CGFloat>) -> CGFloat {
        if height > range.upperBound { return range.upperBound + give(height - range.upperBound) }
        if height < range.lowerBound { return range.lowerBound - give(range.lowerBound - height) }
        return height
    }

    /// `pull` points of finger, as points of movement.
    static func give(_ pull: CGFloat) -> CGFloat {
        let size = abs(pull)
        return (size * reach / (size + reach * 2)) * (pull < 0 ? -1 : 1)
    }
}

/// The arithmetic behind a flight, kept out of the view so it can be tested without a map.
enum MapCameraFlightPlan {
    /// Ground distance between two coordinates, in metres.
    static func travelMetres(from: CLLocationCoordinate2D, to: CLLocationCoordinate2D) -> Double {
        CLLocation(latitude: from.latitude, longitude: from.longitude)
            .distance(from: CLLocation(latitude: to.latitude, longitude: to.longitude))
    }

    /// How long a flight should last, in seconds.
    ///
    /// Apple's own sample code scales this at `travel / 30` capped at five seconds, which is
    /// built for a scripted tour of national parks and is far too slow for tapping a search
    /// result — five seconds of flying to see a coffee shop is a hang, not a transition. This
    /// keeps the same idea (further costs longer) on a range that stays snappy: a few blocks
    /// lands in about three quarters of a second, across the city in a little over one, and
    /// nothing ever takes more than 1.8s no matter how far it is.
    static func duration(travelMetres: Double) -> Double {
        let scaled = 0.7 + max(travelMetres, 0) / 12_000
        return min(max(scaled, 0.7), 1.8)
    }

    /// The height the camera climbs to at the top of the arc.
    ///
    /// Tied to the ground distance so the whole trip is roughly in frame at the apex — that's
    /// what makes the movement legible instead of a blurry smear across the tiles. Taking the
    /// max with both ends means a short hop, where the arc would be shorter than the camera is
    /// already high, simply doesn't climb: it holds its height and descends, which is what a
    /// tap on something already on screen should look like. Capped so a mis-tap on the far side
    /// of the world doesn't fling the camera into orbit.
    static func apexDistance(travelMetres: Double, start: Double, end: Double) -> Double {
        min(max(start, end, travelMetres * 1.4), 2_000_000)
    }
}
