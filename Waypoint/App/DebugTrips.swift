#if DEBUG
import CoreLocation

/// Two fixed trips for screenshots and layout checks, with no Google call and no real fix.
///
/// `-WaypointDebugTransitTrip preview|walk|board|ride|transfer|last` shows a subway trip with a
/// change of trains (Empire State Building to 390 Troutman St by the Q and the L) as the route
/// card, or as a trip under way at that point of it.
///
/// `-WaypointDebugTransitTrip bus|bus-ride` waits for, or rides, an M15 down 2 Av from E 89 St to
/// E 28 St. The itinerary is made up; the buses on the map are the MTA's, live.
///
/// `-WaypointDebugCameraDrive 300` drives north on Ocean Parkway at the speed and red-light
/// cameras at Avenue Y and stops that many metres short of them (negative: past them).
/// `-WaypointDebugCameraSpeed 14` sets the speed in metres a second; the limit there is 25 mph.
enum DebugTrips {
    @MainActor
    static func replay(on map: MapViewModel, navigation: NavigationViewModel, trip: Int,
                       fix: (Int) -> CLLocation) async {
        guard !Task.isCancelled, navigation.isActive, navigation.tripGeneration == trip else { return }
        let wasTracking = map.isTrackingLocation
        if wasTracking { map.stopLocationUpdates() }
        defer { if wasTracking { map.startLocationUpdates() } }
        var second = 0
        while !Task.isCancelled, navigation.isActive, navigation.tripGeneration == trip {
            map.onLocationUpdate?(fix(second))
            second += 1
            try? await Task.sleep(for: .seconds(1))
        }
    }

    @MainActor
    enum Transit {
        static let destinationName = "390 Troutman St"
        static var launch: String? { UserDefaults.standard.string(forKey: "WaypointDebugTransitTrip") }

        static func flushingToBroad(now: Date = Date()) -> RouteOption {
            let start = CLLocationCoordinate2D(latitude: 40.70026, longitude: -73.94113)
            let broad = CLLocationCoordinate2D(latitude: 40.70648, longitude: -74.01106)
            let exchange = CLLocationCoordinate2D(latitude: 40.7069, longitude: -74.0113)
            let path = MTASubwayLines.ridePath(line: "J", from: start, to: broad, referenceLength: 8_000) ?? [start, broad]
            let formatter = ISO8601DateFormatter()
            let ride = TransitStep(lineName: "Nassau Street Local", lineShortName: "J", vehicle: "SUBWAY",
                                   departureStop: "Flushing Av", arrivalStop: "Broad St", numStops: 8,
                                   headsign: "Broad St", color: "#996633",
                                   departureISO: formatter.string(from: now.addingTimeInterval(120)),
                                   arrivalISO: formatter.string(from: now.addingTimeInterval(1320)),
                                   departureCoordinate: start, agency: "MTA New York City Transit", vehicleName: "Subway")
            var route = RouteOption(coordinates: path + [exchange], travelTime: 1440, distanceMeters: 8100,
                                    summary: "J", transitSteps: [ride])
            route.transitLegs = [.walk(minutes: 2), .transit(ride), .walk(minutes: 2)]
            route.transitSegments = [
                TransitSegment(coordinates: path, range: 0..<path.count, isWalk: false, lineLabel: "J",
                               providerColor: ride.color, isSubway: true, rideIndex: 0, seconds: 1200),
                TransitSegment(coordinates: [broad, exchange], range: path.count..<(path.count + 1), isWalk: true,
                               lineLabel: nil, providerColor: nil, isSubway: false, rideIndex: nil, seconds: 120)
            ]
            return route
        }

        static let busDestinationName = "Bellevue Hospital"
        static func bus(now: Date = Date()) -> RouteOption {
            func iso(_ minutes: Double) -> String { ISO8601DateFormatter().string(from: now.addingTimeInterval(minutes * 60)) }
            let line = MTASubwayData.rideStops(line: "M15", from: "2 AV/E 89 ST", to: "2 AV/E 28 ST") ?? []
            guard let first = line.first, let last = line.last else { return route(now: now) }
            let step = TransitStep(lineName: "M15", lineShortName: "M15", vehicle: "BUS", departureStop: "2 Av/E 89 St", arrivalStop: "2 Av/E 28 St",
                                   numStops: line.count - 1, headsign: "South Ferry Via 2 Av", color: "#1d59b3", departureISO: iso(6),
                                   arrivalISO: iso(30), departureCoordinate: first.coordinate, agency: "MTA", vehicleName: "Bus",
                                   arrivalCoordinate: last.coordinate)
            let path = TransitPath(line.map(\.coordinate)), count = max(8, Int(path.length / 40))
            let ride = (0...count).compactMap { path.point(at: path.length * Double($0) / Double(count)) }
            let door = CLLocationCoordinate2D(latitude: 40.7393, longitude: -73.9755)
            let walk = TransitPath([last.coordinate, door])
            let foot = (1...8).compactMap { walk.point(at: walk.length * Double($0) / 8) }
            var route = RouteOption(coordinates: ride + foot, travelTime: 1_800, distanceMeters: path.length + walk.length, summary: "M15", transitSteps: [step])
            route.transitLegs = [.transit(step), .walk(minutes: 6)]
            route.transitSegments = [
                TransitSegment(coordinates: ride, range: 0..<ride.count, isWalk: false, lineLabel: "M15", providerColor: step.color,
                               isSubway: false, rideIndex: 0, seconds: 1_440),
                TransitSegment(coordinates: [last.coordinate] + foot, range: ride.count..<(ride.count + foot.count), isWalk: true,
                               lineLabel: nil, providerColor: nil, isSubway: false, rideIndex: nil, seconds: 360),
            ]
            route.transitStationDots = TransitStationDotBuilder.dots(steps: [step], segments: route.transitSegments, fallbackStops: [])
            return route
        }

        static func route(now: Date = Date()) -> RouteOption {
            func at(_ latitude: Double, _ longitude: Double) -> CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
            func iso(_ minutes: Double) -> String { ISO8601DateFormatter().string(from: now.addingTimeInterval(minutes * 60)) }
            let herald = at(40.74957, -73.98795), unionQ = at(40.73574, -73.99057), unionL = at(40.73479, -73.99073), jefferson = at(40.70661, -73.92291)
            let q = MTASubwayLines.ridePath(line: "Q", from: herald, to: unionQ, referenceLength: 1_560) ?? [herald, unionQ]
            let l = MTASubwayLines.ridePath(line: "L", from: unionL, to: jefferson, referenceLength: 7_300) ?? [unionL, jefferson]
            let steps = [
                TransitStep(lineName: "Broadway Express", lineShortName: "Q", vehicle: "SUBWAY", departureStop: "34 St-Herald Sq",
                            arrivalStop: "14 St-Union Sq", numStops: 1, headsign: "Coney Island-Stillwell Av", color: "#fccc0a",
                            departureISO: iso(6), arrivalISO: iso(9), departureCoordinate: herald,
                            agency: "MTA New York City Transit", vehicleName: "Subway"),
                TransitStep(lineName: "14 Street-Canarsie Local", lineShortName: "L", vehicle: "SUBWAY", departureStop: "14 St-Union Sq",
                            arrivalStop: "Jefferson St", numStops: 9, headsign: "Canarsie-Rockaway Pkwy", color: "#7c858c",
                            departureISO: iso(14), arrivalISO: iso(30), departureCoordinate: unionL,
                            agency: "MTA New York City Transit", vehicleName: "Subway"),
            ]
            let legs: [(points: [CLLocationCoordinate2D], ride: Int?, seconds: Double)] = [
                ([at(40.74844, -73.98566), at(40.74880, -73.98655), at(40.74931, -73.98775), herald], nil, 300),
                (q, 0, 180),
                ([unionQ, unionL], nil, 90),
                (l, 1, 960),
                ([jefferson, at(40.70690, -73.92336), at(40.70742, -73.92288), at(40.70718, -73.92252)], nil, 180),
            ]
            var coordinates: [CLLocationCoordinate2D] = [], segments: [TransitSegment] = []
            for leg in legs {
                let start = coordinates.count
                let from = coordinates.last
                // A few points along every leg, as a provider sends, so a trip can stand partway.
                let path = TransitPath(leg.points)
                let count = max(8, Int(path.length / 40))
                let points = (0...count).compactMap { path.point(at: path.length * Double($0) / Double(count)) }
                coordinates += points
                let step = leg.ride.map { steps[$0] }
                // A walk comes one segment per instruction, as Google sends it; a ride is one.
                let cuts = leg.ride == nil ? [0, points.count / 3, points.count * 2 / 3, points.count] : [0, points.count]
                for (low, high) in zip(cuts, cuts.dropFirst()) where high > low {
                    segments.append(TransitSegment(coordinates: (low > 0 ? [points[low - 1]] : from.map { [$0] } ?? []) + points[low..<high],
                                                   range: (start + low)..<(start + high), isWalk: leg.ride == nil,
                                                   lineLabel: step?.displayLine, providerColor: step?.color, isSubway: leg.ride != nil,
                                                   rideIndex: leg.ride, seconds: leg.seconds * Double(high - low) / Double(points.count)))
                }
            }
            var route = RouteOption(coordinates: coordinates, travelTime: 1_980, distanceMeters: 9_300, summary: "Q, L", transitSteps: steps)
            route.transitLegs = [.walk(minutes: 5), .transit(steps[0]), .walk(minutes: 2), .transit(steps[1]), .walk(minutes: 3)]
            route.fare = "$3.00"
            route.transitSegments = segments
            route.transitStationDots = TransitStationDotBuilder.dots(steps: steps, segments: segments, fallbackStops: [])
            for index in route.transitSegments.indices { route.transitSegments[index].snapToTrackAlignment() }
            return route
        }

        /// The points of a leg as a rider counts them: walk, ride, walk, ride, walk.
        static func legRange(_ leg: Int, of route: RouteOption) -> Range<Int> {
            let rides = route.transitSegments.filter { $0.rideIndex != nil }.map(\.range)
            if leg % 2 == 1 { return rides[leg / 2] }
            return (leg == 0 ? 0 : rides[leg / 2 - 1].upperBound)..<(leg / 2 < rides.count ? rides[leg / 2].lowerBound : route.coordinates.count)
        }

        /// The fix that puts a trip on `route` at a stage of it.
        static func fix(_ stage: String, second: Int, on route: RouteOption) -> CLLocation {
            let (leg, share): (Int, Double) = switch stage {
            case "board": (0, 1)
            case "bus": (1, 0)
            case "bus-ride": (1, 0.45)
            case "ride": (3, 0.45)
            case "transfer": (1, 0.4)
            // By way of the train: a jump straight to the door is not believed.
            case "last": second < 3 ? (3, 0.97) : (4, 0.6)
            default: (0, 0.25)
            }
            let range = legRange(leg, of: route)
            let place = route.coordinates[range.lowerBound + Int(Double(range.count - 1) * share)]
            return CLLocation(coordinate: place, altitude: 0, horizontalAccuracy: 8, verticalAccuracy: 8, course: -1, speed: 1, timestamp: Date())
        }
    }

    enum CameraDrive {
        /// `-WaypointDebugCameraDrive preview` exercises the full route list and camera pins.
        static var preview: Bool { UserDefaults.standard.string(forKey: "WaypointDebugCameraDrive") == "preview" }

        /// `-WaypointDebugCameraRoutes 1`: how many routes the preview offers (3 by default). One
        /// fits the full-height card without scrolling, eight never do, none shows the endpoints.
        static var routeCount: Int {
            UserDefaults.standard.object(forKey: "WaypointDebugCameraRoutes") == nil
                ? 3 : max(0, UserDefaults.standard.integer(forKey: "WaypointDebugCameraRoutes"))
        }

        static let cameras = CLLocationCoordinate2D(latitude: 40.588927, longitude: -73.965361)
        /// From the arguments themselves: user defaults take "-60" for another argument's name.
        static var stopShort: Double? {
            let arguments = ProcessInfo.processInfo.arguments
            guard let index = arguments.firstIndex(of: "-WaypointDebugCameraDrive"), arguments.indices.contains(index + 1) else { return nil }
            return Double(arguments[index + 1])
        }
        static var speed: Double {
            let speed = UserDefaults.standard.double(forKey: "WaypointDebugCameraSpeed")
            return speed > 0 ? speed : 10
        }
        static let course = 9.4
        /// How far before its stopping place the drive begins.
        static let runUp = 120.0

        /// Straight up the parkway, from 700 m before the cameras to 600 m after them.
        static var route: RouteOption {
            let start = RadarGeometry.destination(from: cameras, bearingDegrees: course + 180, distanceMeters: 700)
            let points = stride(from: 0.0, through: 1_300, by: 50).map { RadarGeometry.destination(from: start, bearingDegrees: course, distanceMeters: $0) }
            var route = RouteOption(coordinates: points, travelTime: 240, distanceMeters: 1_300, summary: "Ocean Pkwy", transitSteps: [])
            route.steps = [
                RouteStep(instruction: "Turn right onto Avenue X", distanceMeters: 950, startCoordinate: points[0], maneuver: "TURN_RIGHT"),
                RouteStep(instruction: "Arrive at Avenue X", distanceMeters: 350, startCoordinate: points[19], maneuver: "ARRIVE_STOP"),
            ]
            return route
        }

        /// One fix a second, `second` seconds into the drive.
        static func fix(second: Int, stopShort: Double) -> CLLocation {
            let run = max(0, 700 - stopShort), driven = min(max(0, run - runUp) + Double(second) * speed, run)
            let from = RadarGeometry.destination(from: cameras, bearingDegrees: course + 180, distanceMeters: 700)
            return CLLocation(coordinate: RadarGeometry.destination(from: from, bearingDegrees: course, distanceMeters: driven), altitude: 0,
                              horizontalAccuracy: 5, verticalAccuracy: 5, course: course, courseAccuracy: 3,
                              speed: driven < run ? speed : 0, speedAccuracy: 1, timestamp: Date())
        }
    }
}
#endif
