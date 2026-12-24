import CoreLocation
import SwiftUI

/// One enforcement device on the road, plus the patch of road it can actually see.
///
/// The position and type come from real data — OpenStreetMap, or a speed trap this driver
/// reported themselves (see `SpeedCameraService`). The coverage geometry (`beamAngle`,
/// `rangeMeters`) is not something any public dataset records, so it's the type's typical
/// coverage rather than a measurement of this particular camera. Where the direction the camera
/// faces isn't known either, `beamAngle` is a full 360° so the zone is drawn as a disc around the
/// pole instead of a cone pointing a way nobody said it points.
struct SpeedCamera: Identifiable, Hashable, Sendable {
    enum CameraType: String, CaseIterable, Codable, Identifiable, Sendable {
        /// A mobile check — a police car with a radar gun. Only ever driver-reported; nothing
        /// public maps these, because they move.
        case speedTrap
        case redLight
        /// One camera for both: it tickets running the light and speeding through it.
        case redLightSpeed
        /// Section control: one camera at each end, timing you between them.
        case averageSpeed
        case fixedRadar
        /// A cashless toll gantry: cameras and tag readers over the lanes that bill the plate
        /// (E-ZPass, Tolls by Mail, SunPass). OSM `highway=toll_gantry`, or `enforcement=toll`.
        case tollGantry
        /// A staffed or machine toll plaza across the road. OSM `barrier=toll_booth`.
        case tollBooth
        /// A traffic-watch camera (a DOT webcam). It sees the road but issues nothing, so it
        /// is drawn on the map with its live picture and never alerts.
        case trafficCamera

        var id: String { rawValue }

        var title: String {
            switch self {
            case .speedTrap: "Speed Trap"
            case .redLight: "Red-Light Camera"
            case .redLightSpeed: "Red-Light and Speed Camera"
            case .averageSpeed: "Average Speed"
            case .fixedRadar: "Speed Camera"
            case .tollGantry: "Toll Camera"
            case .tollBooth: "Toll Plaza"
            case .trafficCamera: "Traffic Camera"
            }
        }

        /// What a driver calls it, for the warning spoken, posted to the Lock Screen and shown
        /// on CarPlay: "Speed camera ahead", never the data's "fixed radar".
        var plainName: String {
            switch self {
            case .speedTrap: "Speed trap"
            case .redLight: "Red-light camera"
            case .redLightSpeed: "Red-light and speed camera"
            case .averageSpeed: "Average speed zone"
            case .fixedRadar: "Speed camera"
            case .tollGantry: "Toll"
            case .tollBooth: "Toll plaza"
            case .trafficCamera: "Traffic camera"
            }
        }

        var symbol: String {
            switch self {
            case .speedTrap: "light.beacon.max.fill"
            case .redLight, .redLightSpeed: "camera.fill"
            case .averageSpeed: "timer"
            case .fixedRadar: "dot.radiowaves.forward"
            case .tollGantry: "dollarsign"
            case .tollBooth: "dollarsign.square.fill"
            case .trafficCamera: "video.fill"
            }
        }

        /// Resting colour of the marker and its cone. Red and orange are deliberately left out —
        /// those are the alert states, and a cone that's always red can't tell you it's live.
        var tint: Color {
            switch self {
            case .speedTrap: .pink
            case .redLight, .redLightSpeed: .green
            case .averageSpeed: .purple
            case .fixedRadar: .cyan
            case .tollGantry, .tollBooth: .indigo
            case .trafficCamera: .blue
            }
        }

        /// Typical spread of this kind of device, in degrees.
        var defaultBeamAngle: Double {
            switch self {
            case .speedTrap: 50
            case .redLight, .redLightSpeed: 60
            case .averageSpeed: 40
            case .fixedRadar: 40
            // A gantry spans every lane and a plaza the whole road: no useful direction.
            case .tollGantry, .tollBooth, .trafficCamera: 360
            }
        }

        /// Typical reach of this kind of device, in metres.
        var defaultRangeMeters: Double {
            switch self {
            case .speedTrap: 100
            case .redLight, .redLightSpeed: 60
            case .averageSpeed: 90
            case .fixedRadar: 100
            case .tollGantry: 60
            case .tollBooth: 80
            case .trafficCamera: 40
            }
        }

        /// Whether the driver is warned about it. A traffic webcam fines nobody; warning about
        /// one would teach drivers to tune the warnings out.
        var alertsDriver: Bool { self != .trafficCamera }

        /// Toll points bill the plate whatever the speed, so there is no limit to hold and no
        /// "over the limit" to say.
        var isToll: Bool { self == .tollGantry || self == .tollBooth }

        /// Whether two sources can mean the same device: the same kind, or a camera for both
        /// the light and speed against either one.
        func matches(_ other: Self) -> Bool {
            if self == other { return true }
            let both: Set<Self> = [self, other]
            return both == [.redLightSpeed, .redLight] || both == [.redLightSpeed, .fixedRadar]
        }
    }

    let id: UUID
    let coordinate: CLLocationCoordinate2D
    /// Azimuth the camera points along, clockwise from true north. Meaningless when
    /// `isOmnidirectional`.
    let headingDegrees: Double
    /// Total spread of the beam, in degrees. 360 means the direction isn't known.
    let beamAngle: Double
    let rangeMeters: Double
    let type: CameraType
    /// The limit the camera enforces, where the data says so.
    var maxSpeedKph: Int? = nil
    /// Set for driver reports, which expire; nil for fixed infrastructure.
    var reportedAt: Date? = nil
    /// What the source calls it: "Verrazzano-Narrows Bridge", "QBB @ Crescent St".
    var name: String? = nil
    /// A live still from a traffic camera, refreshed by the source every few seconds.
    var liveImageURL: URL? = nil
    /// The other toll points merged into this one (one per lane or carriageway of the same
    /// gantry or plaza). The representative can be the far carriageway's node; the route is
    /// judged against all of them.
    var members: [CLLocationCoordinate2D] = []
    /// The source names the traffic it watches ("NB", a travel bearing), so other traffic is
    /// never warned. OpenStreetMap's `direction` is mapped both ways and doesn't count.
    var watchesNamedTraffic = false

    var isOmnidirectional: Bool { beamAngle >= 360 }

    /// Where it is: its own point, then any merged into it.
    var points: [CLLocationCoordinate2D] { [coordinate] + members }

    /// The same camera (same id, so said once) drawn and judged at another of its points.
    func relocated(to point: CLLocationCoordinate2D) -> SpeedCamera {
        var moved = SpeedCamera(id: id, coordinate: point, headingDegrees: headingDegrees, beamAngle: beamAngle,
                                rangeMeters: rangeMeters, type: type, maxSpeedKph: maxSpeedKph, reportedAt: reportedAt,
                                name: name, liveImageURL: liveImageURL)
        moved.watchesNamedTraffic = watchesNamedTraffic
        moved.members = points.filter { $0.latitude != point.latitude || $0.longitude != point.longitude }
        return moved
    }

    /// The same camera, also enforcing `type`: where one source knows of only one of the things it does.
    /// It reaches as far as the wider of the two, and keeps its own direction and limit.
    func enforcing(_ type: CameraType, maxSpeedKph limit: Int?) -> SpeedCamera {
        var both = SpeedCamera(id: id, coordinate: coordinate, headingDegrees: headingDegrees,
                               beamAngle: isOmnidirectional ? 360 : max(beamAngle, type.defaultBeamAngle),
                               rangeMeters: max(rangeMeters, type.defaultRangeMeters), type: type,
                               maxSpeedKph: maxSpeedKph ?? limit, reportedAt: reportedAt, name: name, liveImageURL: liveImageURL)
        both.members = members
        both.watchesNamedTraffic = watchesNamedTraffic
        return both
    }

    /// The same camera for only one of the two things it does, the other being another source's.
    func only(_ type: CameraType) -> SpeedCamera {
        var one = SpeedCamera(id: id, coordinate: coordinate, headingDegrees: headingDegrees,
                              beamAngle: isOmnidirectional ? 360 : type.defaultBeamAngle,
                              rangeMeters: type.defaultRangeMeters, type: type,
                              maxSpeedKph: type == .redLight ? nil : maxSpeedKph, reportedAt: reportedAt, name: name, liveImageURL: liveImageURL)
        one.members = members
        one.watchesNamedTraffic = watchesNamedTraffic
        return one
    }

    /// "25 mph" / "40 km/h", when the limit is known.
    func formattedLimit(usesMiles: Bool) -> String? {
        limit(usesMiles: usesMiles).map { usesMiles ? "\($0) mph" : "\($0) km/h" }
    }

    /// The enforced limit in the driver's units: 40 km/h is 25 mph.
    func limit(usesMiles: Bool) -> Int? {
        guard let maxSpeedKph else { return nil }
        return usesMiles ? Int((Double(maxSpeedKph) * 0.621371).rounded()) : maxSpeedKph
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id
            && lhs.coordinate.latitude == rhs.coordinate.latitude
            && lhs.coordinate.longitude == rhs.coordinate.longitude
            && lhs.headingDegrees == rhs.headingDegrees
            && lhs.beamAngle == rhs.beamAngle
            && lhs.rangeMeters == rhs.rangeMeters
            && lhs.type == rhs.type
            && lhs.maxSpeedKph == rhs.maxSpeedKph
            && lhs.name == rhs.name
            && lhs.liveImageURL == rhs.liveImageURL
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

extension SpeedCamera {
    /// The OSM id and cone index a `stableID` was made from, for ordering a toll group by its
    /// lowest id. Other ids sort after every OSM one.
    var osmOrder: OSMOrder {
        let b = id.uuid
        guard b.6 == 0x50 else { return OSMOrder(node: .max, index: .max) }
        let node = [b.8, b.9, b.10, b.11, b.12, b.13, b.14, b.15].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        let index = [b.0, b.1, b.2, b.3].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return OSMOrder(node: Int64(bitPattern: node), index: index)
    }

    struct OSMOrder: Comparable {
        let node: Int64
        let index: UInt32
        static func < (a: Self, b: Self) -> Bool { (a.node, a.index) < (b.node, b.index) }
    }

    /// A stable id for a camera that came from OpenStreetMap.
    ///
    /// The map diffs annotations by id, so a random UUID per fetch would tear down and rebuild
    /// every marker each time the area refreshed. `index` separates the cones of a node tagged
    /// with more than one direction.
    static func stableID(osmNodeID: Int64, index: Int = 0) -> UUID {
        var bytes = [UInt8](repeating: 0, count: 16)
        withUnsafeBytes(of: UInt32(truncatingIfNeeded: index).bigEndian) { raw in
            for (offset, byte) in raw.enumerated() { bytes[offset] = byte }
        }
        // Version nibble of a name-based UUID, in a byte nothing else uses, so these can't be
        // mistaken for random ones.
        bytes[6] = 0x50
        withUnsafeBytes(of: osmNodeID.bigEndian) { raw in
            for (offset, byte) in raw.enumerated() { bytes[8 + offset] = byte }
        }
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}
