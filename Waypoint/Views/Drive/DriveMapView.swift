import MapKit
import SwiftUI

/// The drive screen's map: the car, the cameras, their coverage cones, and a searched-for pin.
struct DriveMapView: View {
    @Bindable var controller: DriveMapController
    let session: DriveSession
    let searchedPlace: MKMapItem?

    var body: some View {
        let cameras = session.visibleCameras
        let alert = session.alert
        let mapHeading = controller.currentCamera?.heading ?? 0

        Map(position: $controller.cameraPosition) {
            // The real dot would sit still wherever the phone is while the demo car drives off.
            if let demo = session.demoFix {
                Annotation("Demo car", coordinate: demo.coordinate, anchor: .center) {
                    DemoCarPuck(course: demo.course - mapHeading)
                }
                .annotationTitles(.hidden)
            } else {
                UserAnnotation()
            }

            if session.settings.showsCoverageCones {
                ForEach(cameras) { camera in
                    let tint = coneTint(for: camera, alert: alert)
                    MapPolygon(coordinates: camera.coveragePolygon)
                        .foregroundStyle(tint.opacity(alert?.camera.id == camera.id ? 0.35 : 0.2))
                        .stroke(tint, lineWidth: alert?.camera.id == camera.id ? 3 : 1.5)
                }
                // Above the road network so the cone reads as lying on the road it watches, but
                // under labels so it never hides a street name.
                .mapOverlayLevel(level: .aboveRoads)
            }

            ForEach(cameras) { camera in
                Annotation(camera.type.title, coordinate: camera.coordinate, anchor: .center) {
                    SpeedCameraMarker(
                        camera: camera,
                        alertLevel: alert?.camera.id == camera.id ? alert?.level : nil,
                        mapHeading: mapHeading
                    )
                }
                .annotationTitles(.hidden)
            }

            if let searchedPlace {
                Marker(item: searchedPlace)
            }
        }
        .mapStyle(controller.layer.style)
        // The side rail replaces every stock control; MapKit's own compass would be a second,
        // disagreeing one in the corner.
        .mapControls {}
        .onMapCameraChange(frequency: .continuous) { context in
            controller.cameraDidChange(context.camera)
        }
        .onMapCameraChange(frequency: .onEnd) { context in
            // Browsing somewhere else should show that area's cameras too, not just the car's.
            if controller.tracking == .freeRoam {
                session.cameras.refresh(around: context.region.center)
            }
        }
        .onChange(of: controller.cameraPosition) {
            controller.positionDidChange()
        }
    }

    private func coneTint(for camera: SpeedCamera, alert: SpeedCameraAlert?) -> Color {
        if let alert, alert.camera.id == camera.id { return alert.level.tint }
        return camera.type.tint
    }
}

/// Stands in for the user location dot during a demo drive, pointing the way the car is going.
private struct DemoCarPuck: View {
    /// Course relative to the map's rotation.
    let course: Double

    var body: some View {
        Image(systemName: "location.north.fill")
            .font(.system(size: 18, weight: .bold))
            .foregroundStyle(.white)
            .rotationEffect(.degrees(course))
            .frame(width: 36, height: 36)
            .background(Circle().fill(.blue.gradient))
            .overlay(Circle().stroke(.white, lineWidth: 3))
            .shadow(color: .black.opacity(0.3), radius: 4, y: 2)
            .accessibilityIdentifier("demoCarPuck")
    }
}

/// The pole: a badge in the camera's colour, with a notch showing which way it faces.
struct SpeedCameraMarker: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let camera: SpeedCamera
    let alertLevel: SpeedCameraAlert.Level?
    /// The map's own rotation, so the notch points the camera's real-world way on screen.
    let mapHeading: Double

    private var tint: Color { alertLevel?.tint ?? camera.type.tint }

    var body: some View {
        ZStack {
            if alertLevel == .inZone, !reduceMotion {
                Circle()
                    .stroke(tint, lineWidth: 3)
                    .frame(width: 34, height: 34)
                    .phaseAnimator([false, true]) { ring, expanded in
                        ring.scaleEffect(expanded ? 1.9 : 1).opacity(expanded ? 0 : 0.9)
                    } animation: { _ in .easeOut(duration: 1.1) }
            }

            if !camera.isOmnidirectional {
                Image(systemName: "arrowtriangle.up.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(tint)
                    .offset(y: -22)
                    .rotationEffect(.degrees(camera.headingDegrees - mapHeading))
            }

            Circle()
                .fill(tint.gradient)
                .frame(width: 32, height: 32)
                .overlay(Circle().stroke(.white, lineWidth: 2.5))
                .shadow(color: .black.opacity(0.35), radius: 3, y: 1.5)

            Image(systemName: camera.type.symbol)
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(.white)
        }
        .frame(width: 52, height: 52)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        var parts = [camera.type.title]
        if let limit = camera.formattedLimit(usesMiles: Locale.current.measurementSystem != .metric) {
            parts.append("limit \(limit)")
        }
        if camera.reportedAt != nil { parts.append("reported by you") }
        return parts.joined(separator: ", ")
    }
}
