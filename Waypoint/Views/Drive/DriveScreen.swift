import MapKit
import SwiftUI

/// The live driving map: speed camera cones on a 3D-capable map, a side rail of camera controls,
/// and a HUD of speed, limit and alerts over a bottom tab bar.
///
/// Built from parts that each own one job — `DriveMapController` the camera, `DriveSession` the
/// GPS, cameras and alerts, and the views under `Views/Drive` the drawing — so this file is only
/// the layout that puts them on screen together.
struct DriveScreen: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var session = DriveSession()
    @State private var map = DriveMapController()
    @State private var tab: DriveTab = .drive
    @State private var isShowingLayers = false
    @State private var isSearching = false
    @State private var searchedPlace: MKMapItem?

    private var userCoordinate: CLLocationCoordinate2D? {
        session.fix?.coordinate
    }

    var body: some View {
        ZStack {
            DriveMapView(controller: map, session: session, searchedPlace: searchedPlace)
                .ignoresSafeArea()

            VStack(spacing: 12) {
                topBanner
                Spacer(minLength: 0)
                bottomHUD
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 4)

            HStack {
                Spacer()
                DriveSideRail(
                    tracking: map.tracking,
                    perspective: map.perspective,
                    mapHeading: map.currentCamera?.heading ?? 0,
                    isRotated: map.isRotated,
                    onLayers: { isShowingLayers = true },
                    onLocation: {
                        map.cycleTracking(
                            userLocation: session.fix,
                            compassHeading: session.compassHeading,
                            reduceMotion: reduceMotion
                        )
                    },
                    onAlignNorth: { map.alignNorth(reduceMotion: reduceMotion) },
                    onTogglePerspective: {
                        map.togglePerspective(userLocation: userCoordinate, reduceMotion: reduceMotion)
                    },
                    onSearch: { isSearching = true }
                )
                .padding(.trailing, 12)
            }
            // Sits in the band between the banner and the HUD, so neither can slide over it.
            .padding(.bottom, tab == .drive ? 40 : 300)
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: tab)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: session.alert)
        .task {
            await session.run()
        }
        .onChange(of: session.fix?.timestamp) {
            guard let fix = session.fix else { return }
            map.follow(fix, compassHeading: session.compassHeading, reduceMotion: reduceMotion)
        }
        .onChange(of: session.settings.enabledTypes) {
            session.reevaluate()
        }
        .sheet(isPresented: $isShowingLayers) {
            DriveLayerSheet(layer: $map.layer, onClose: { isShowingLayers = false })
                .presentationDetents([.height(250)])
                .presentationDragIndicator(.hidden)
                .presentationBackground(.regularMaterial)
                .presentationCornerRadius(28)
        }
        .sheet(isPresented: $isSearching) {
            DriveSearchSheet(region: searchRegion) { item in
                searchedPlace = item
                tab = .drive
                map.focus(on: item.location.coordinate, reduceMotion: reduceMotion)
            }
        }
        .statusBarHidden(false)
    }

    @ViewBuilder
    private var topBanner: some View {
        if session.isLocationDenied {
            LocationDeniedBanner()
                .transition(.move(edge: .top).combined(with: .opacity))
        } else if let alert = session.alert {
            CameraAlertBanner(
                alert: alert,
                distanceText: session.formattedDistance(alert.distanceMeters),
                usesMiles: session.usesMiles
            )
            .transition(.move(edge: .top).combined(with: .opacity))
        } else if let searchedPlace {
            SearchedPlaceChip(item: searchedPlace) {
                self.searchedPlace = nil
                map.setTracking(
                    .centerOnUser,
                    userLocation: session.fix,
                    compassHeading: session.compassHeading,
                    reduceMotion: reduceMotion
                )
            }
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    private var bottomHUD: some View {
        VStack(alignment: .leading, spacing: 10) {
            if tab == .drive {
                DriveSpeedCluster(
                    speed: session.currentSpeed,
                    unit: session.speedUnit,
                    limit: session.speedLimit.display,
                    isOverLimit: session.isOverSpeedLimit
                )
                .transition(.opacity)
            } else {
                panel
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 28))
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            DriveTabBar(
                selection: $tab,
                cameraCount: session.visibleCameras.count,
                onEnd: { dismiss() }
            )
        }
    }

    @ViewBuilder
    private var panel: some View {
        switch tab {
        case .drive:
            EmptyView()
        case .cameras:
            NearbyCamerasPanel(session: session) { camera in
                tab = .drive
                map.focus(on: camera.coordinate, distance: 500, reduceMotion: reduceMotion)
            }
        case .settings:
            VStack(alignment: .leading, spacing: 14) {
                DriveSettingsPanel(settings: session.settings)
                #if DEBUG
                Divider()
                demoDriveRow
                #endif
            }
        }
    }

    #if DEBUG
    @State private var demoUnavailable = false

    private var demoDriveRow: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Demo Drive").font(.subheadline.weight(.semibold))
                Text(demoUnavailable ? "No cameras loaded nearby yet." : "Drives through the nearest camera.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(session.isDemoDriving ? "Stop" : "Start") {
                if session.isDemoDriving {
                    session.stopDemoDrive()
                } else {
                    startDemoDrive()
                }
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("demoDriveButton")
        }
    }

    /// Back to the map in the cockpit view, following the demo car's heading, so the run is seen
    /// the way a driver would see it.
    private func startDemoDrive() {
        demoUnavailable = !session.startDemoDrive(near: map.currentCamera?.centerCoordinate)
        guard !demoUnavailable else { return }
        tab = .drive
        searchedPlace = nil
        if map.perspective != .cockpit {
            map.togglePerspective(userLocation: session.fix?.coordinate, reduceMotion: reduceMotion)
        }
        map.setTracking(.headingFollow, userLocation: session.fix, compassHeading: nil, reduceMotion: reduceMotion)
    }
    #endif

    private var searchRegion: MKCoordinateRegion? {
        guard let center = userCoordinate ?? map.currentCamera?.centerCoordinate else { return nil }
        return MKCoordinateRegion(center: center, latitudinalMeters: 30_000, longitudinalMeters: 30_000)
    }
}

/// What the map flew to, and the way back to the car.
private struct SearchedPlaceChip: View {
    let item: MKMapItem
    let onClear: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "mappin.circle.fill")
                .font(.title2)
                .foregroundStyle(.red)
            Text(item.name ?? "Selected place")
                .font(.headline)
                .lineLimit(1)
            Spacer(minLength: 0)
            Button("Back to Car", action: onClear)
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.bordered)
        }
        .padding(12)
        .glassEffect(.regular, in: Capsule())
    }
}
