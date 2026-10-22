import Foundation
import CoreLocation

public enum CameraType: String, Codable, CaseIterable, Sendable {
    case speedTrap
    case redLight
    case averageSpeed
    case fixedRadar

    public var displayName: String {
        switch self {
        case .speedTrap: return "Speed Trap"
        case .redLight: return "Red Light Camera"
        case .averageSpeed: return "Average Speed Zone"
        case .fixedRadar: return "Fixed Radar"
        }
    }

    public var systemImage: String {
        switch self {
        case .speedTrap: return "light.beacon.max.fill"
        case .redLight: return "light.strip.2"
        case .averageSpeed: return "gauge.with.dots.needle.67percent"
        case .fixedRadar: return "camera.metering.spot"
        }
    }
}

public struct SpeedCamera: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let latitude: Double
    public let longitude: Double
    public let headingDegrees: Double   // direction the camera points (0–360)
    public let beamAngle: Double        // spread, 40–60°
    public let rangeMeters: Double      // 60–100 m
    public let type: CameraType
    public let maxspeedKph: Int?
    public let isUserReported: Bool

    public var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    public init(
        id: UUID = UUID(),
        coordinate: CLLocationCoordinate2D,
        headingDegrees: Double,
        beamAngle: Double = 50.0,
        rangeMeters: Double = 85.0,
        type: CameraType,
        maxspeedKph: Int? = nil,
        isUserReported: Bool = false
    ) {
        self.id = id
        self.latitude = coordinate.latitude
        self.longitude = coordinate.longitude
        self.headingDegrees = ConeGeometry.normalizeAngle(headingDegrees)
        self.beamAngle = min(max(beamAngle, 40.0), 60.0)
        self.rangeMeters = min(max(rangeMeters, 60.0), 100.0)
        self.type = type
        self.maxspeedKph = maxspeedKph
        self.isUserReported = isUserReported
    }
}
