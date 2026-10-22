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
        /// Section control: one camera at each end, timing you between them.
        case averageSpeed
        case fixedRadar

        var id: String { rawValue }

        var title: String {
            switch self {
            case .speedTrap: "Speed Trap"
            case .redLight: "Red-Light Camera"
            case .averageSpeed: "Average Speed"
            case .fixedRadar: "Fixed Radar"
            }
        }

        var symbol: String {
            switch self {
            case .speedTrap: "light.beacon.max.fill"
            case .redLight: "camera.fill"
            case .averageSpeed: "timer"
            case .fixedRadar: "dot.radiowaves.forward"
            }
        }

        /// Resting colour of the marker and its cone. Red and orange are deliberately left out —
        /// those are the alert states, and a cone that's always red can't tell you it's live.
        var tint: Color {
            switch self {
            case .speedTrap: .pink
            case .redLight: .green
            case .averageSpeed: .purple
            case .fixedRadar: .cyan
            }
        }

        /// Typical spread of this kind of device, in degrees.
        var defaultBeamAngle: Double {
            switch self {
            case .speedTrap: 50
            case .redLight: 60
            case .averageSpeed: 40
            case .fixedRadar: 40
            }
        }

        /// Typical reach of this kind of device, in metres.
        var defaultRangeMeters: Double {
            switch self {
            case .speedTrap: 100
            case .redLight: 60
            case .averageSpeed: 90
            case .fixedRadar: 100
            }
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

    var isOmnidirectional: Bool { beamAngle >= 360 }

    /// "25 mph" / "40 km/h", when the limit is known.
    func formattedLimit(usesMiles: Bool) -> String? {
        guard let maxSpeedKph else { return nil }
        return usesMiles
            ? "\(Int((Double(maxSpeedKph) * 0.621371).rounded())) mph"
            : "\(maxSpeedKph) km/h"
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
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

extension SpeedCamera {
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
