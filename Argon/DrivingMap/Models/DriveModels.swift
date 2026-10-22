import Foundation
import CoreLocation

public enum MapLayerStyle: String, CaseIterable, Identifiable, Sendable {
    case standardVector = "Default Vector"
    case satellite3D = "3D Satellite"

    public var id: String { rawValue }
}

public enum TrackingMode: Equatable, Sendable {
    case freeRoam
    case centerOnUser
    case headingFollow

    public var systemImage: String {
        switch self {
        case .freeRoam: return "location"
        case .centerOnUser: return "location.fill"
        case .headingFollow: return "location.north.line.fill"
        }
    }

    public var label: String {
        switch self {
        case .freeRoam: return "Free"
        case .centerOnUser: return "Centered"
        case .headingFollow: return "Heading"
        }
    }
}

public enum DriveTab: String, CaseIterable, Identifiable, Sendable {
    case drive = "Drive"
    case cameras = "Cameras"
    case report = "Report"
    case settings = "Settings"

    public var id: String { rawValue }

    public var icon: String {
        switch self {
        case .drive: return "steeringwheel"
        case .cameras: return "video.badge.waveform"
        case .report: return "exclamationmark.bubble.fill"
        case .settings: return "gearshape.fill"
        }
    }
}

public enum AlertLevel: Equatable, Sendable {
    case none
    case approaching
    case insideZone
}

public struct CameraAlertState: Equatable, Sendable {
    public let level: AlertLevel
    public let camera: SpeedCamera?
    public let distanceMeters: Double

    public static let clear = CameraAlertState(level: .none, camera: nil, distanceMeters: 0)
}
