import SwiftUI
import MapKit
import Observation

@MainActor
@Observable
public final class MapCameraController {
    public var cameraPosition: MapCameraPosition
    public private(set) var trackingMode: TrackingMode = .centerOnUser
    public private(set) var is3DPitchEnabled: Bool = true
    public var layerStyle: MapLayerStyle = .standardVector
    public private(set) var visibleRegion: MKCoordinateRegion

    public var currentPitchDegrees: Double {
        is3DPitchEnabled ? 60.0 : 0.0
    }

    private var lastCameraHeading: Double = 0.0
    private var isProgrammaticCameraUpdate: Bool = false

    public init(
        initialCenter: CLLocationCoordinate2D = CLLocationCoordinate2D(latitude: 40.7580, longitude: -74.0020)
    ) {
        let initialRegion = MKCoordinateRegion(
            center: initialCenter,
            span: MKCoordinateSpan(latitudeDelta: 0.008, longitudeDelta: 0.008)
        )
        self.visibleRegion = initialRegion
        self.cameraPosition = .camera(
            MapCamera(
                centerCoordinate: initialCenter,
                distance: 650,
                heading: 0,
                pitch: 60.0
            )
        )
    }

    public var resolvedMapStyle: MapStyle {
        switch layerStyle {
        case .standardVector:
            return .standard(elevation: .realistic, pointsOfInterest: .excludingAll, showsTraffic: true)
        case .satellite3D:
            return .imagery(elevation: .realistic)
        }
    }

    /// Cycles tracking mode: freeRoam -> centerOnUser -> headingFollow -> centerOnUser
    public func cycleTrackingMode(userLocation: CLLocation?, userHeading: Double) {
        switch trackingMode {
        case .freeRoam:
            trackingMode = .centerOnUser
            applyCameraForCurrentState(userLocation: userLocation, userHeading: userHeading)
        case .centerOnUser:
            trackingMode = .headingFollow
            isProgrammaticCameraUpdate = true
            withAnimation(.easeInOut(duration: 0.45)) {
                cameraPosition = .userLocation(followsHeading: true, fallback: cameraPosition)
            }
        case .headingFollow:
            trackingMode = .centerOnUser
            applyCameraForCurrentState(userLocation: userLocation, userHeading: userHeading)
        }
    }

    /// Toggles between 0° (2D top-down) and 60° (3D cockpit) while preserving center and heading.
    public func togglePitch(userLocation: CLLocation?, userHeading: Double) {
        is3DPitchEnabled.toggle()
        let center = userLocation?.coordinate ?? visibleRegion.center
        let heading = (trackingMode == .headingFollow) ? userHeading : lastCameraHeading

        // If currently using `.userLocation(followsHeading: true)`, transition smoothly via MapCamera
        // so pitch is explicitly animated between 0° and 60°.
        isProgrammaticCameraUpdate = true
        withAnimation(.spring(duration: 0.5, bounce: 0.12)) {
            cameraPosition = .camera(
                MapCamera(
                    centerCoordinate: center,
                    distance: is3DPitchEnabled ? 550 : 950,
                    heading: heading,
                    pitch: currentPitchDegrees
                )
            )
        }
    }

    public func syncWithUserMovement(location: CLLocation, heading: Double) {
        guard trackingMode != .freeRoam else { return }

        if trackingMode == .headingFollow && cameraPosition.followsUserHeading {
            // Native MapKit `.userLocation(followsHeading: true)` is handling updates
            return
        }

        let targetHeading = (trackingMode == .headingFollow) ? heading : lastCameraHeading
        isProgrammaticCameraUpdate = true
        withAnimation(.linear(duration: 0.24)) {
            cameraPosition = .camera(
                MapCamera(
                    centerCoordinate: location.coordinate,
                    distance: is3DPitchEnabled ? 550 : 950,
                    heading: targetHeading,
                    pitch: currentPitchDegrees
                )
            )
        }
    }

    public func focusOnCoordinate(_ coordinate: CLLocationCoordinate2D, title: String? = nil) {
        trackingMode = .freeRoam
        isProgrammaticCameraUpdate = true
        withAnimation(.easeInOut(duration: 0.6)) {
            cameraPosition = .camera(
                MapCamera(
                    centerCoordinate: coordinate,
                    distance: 600,
                    heading: lastCameraHeading,
                    pitch: currentPitchDegrees
                )
            )
        }
    }

    public func handleUserPanGesture() {
        if trackingMode != .freeRoam {
            trackingMode = .freeRoam
        }
    }

    public func onMapCameraChange(_ context: MapCameraUpdateContext) {
        visibleRegion = context.region
        lastCameraHeading = context.camera.heading
        if !cameraPosition.followsUserLocation && !isProgrammaticCameraUpdate {
            trackingMode = .freeRoam
        }
        isProgrammaticCameraUpdate = false
    }

    private func applyCameraForCurrentState(userLocation: CLLocation?, userHeading: Double) {
        let center = userLocation?.coordinate ?? visibleRegion.center
        let heading = (trackingMode == .headingFollow) ? userHeading : 0.0
        isProgrammaticCameraUpdate = true
        withAnimation(.easeInOut(duration: 0.45)) {
            cameraPosition = .camera(
                MapCamera(
                    centerCoordinate: center,
                    distance: is3DPitchEnabled ? 550 : 950,
                    heading: heading,
                    pitch: currentPitchDegrees
                )
            )
        }
    }
}
