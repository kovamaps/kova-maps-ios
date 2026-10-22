import SwiftUI
import MapKit

public struct CameraConeOverlay: MapContent {
    public let camera: SpeedCamera
    public let alertLevel: AlertLevel

    public init(camera: SpeedCamera, alertLevel: AlertLevel) {
        self.camera = camera
        self.alertLevel = alertLevel
    }

    public var body: some MapContent {
        let sector = ConeGeometry.sectorCoordinates(
            origin: camera.coordinate,
            bearingDegrees: camera.headingDegrees,
            spreadDegrees: camera.beamAngle,
            radiusMeters: camera.rangeMeters,
            steps: 20
        )

        MapPolygon(coordinates: sector)
            .foregroundStyle(coneColor.opacity(fillOpacity))
            .stroke(coneColor.opacity(0.92), lineWidth: strokeWidth)
    }

    private var coneColor: Color {
        switch alertLevel {
        case .insideZone:
            return .red
        case .approaching:
            return .orange
        case .none:
            switch camera.type {
            case .speedTrap: return .purple
            case .redLight: return .pink
            case .averageSpeed: return .indigo
            case .fixedRadar: return .cyan
            }
        }
    }

    private var fillOpacity: Double {
        switch alertLevel {
        case .insideZone: return 0.48
        case .approaching: return 0.36
        case .none: return 0.22
        }
    }

    private var strokeWidth: CGFloat {
        switch alertLevel {
        case .insideZone: return 3.0
        case .approaching: return 2.2
        case .none: return 1.5
        }
    }
}
