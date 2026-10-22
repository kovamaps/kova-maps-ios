import SwiftUI
import MapKit
import CoreLocation

@MainActor
public struct DriveMapView: View {
    @State private var locationManager = LocationManager()
    @State private var cameraController = MapCameraController()
    @State private var cameraService = SpeedCameraService()

    @State private var selectedTab: DriveTab = .drive
    @State private var isShowingLayerSheet = false
    @State private var isShowingQuickSearch = false
    @State private var searchQuery = ""
    @State private var searchResults: [MKMapItem] = []
    @State private var useMphUnits = true

    public init() {}

    private var activeAlert: CameraAlertState {
        guard let loc = locationManager.currentLocation else { return .clear }
        return CameraAlertEngine.evaluateMostUrgent(
            userCoordinate: loc.coordinate,
            userHeadingDegrees: locationManager.currentHeadingDegrees,
            cameras: cameraService.cameras
        )
    }

    public var body: some View {
        ZStack {
            mapLayer
                .ignoresSafeArea()

            // Top HUD: Alert Banner + Permission Warning
            VStack(spacing: 10) {
                AlertBanner(alertState: activeAlert)

                if locationManager.isDeniedOrRestricted && !locationManager.isSimulatingDrive {
                    permissionBanner
                }

                if let errorMsg = cameraService.lastErrorMessage {
                    Text(errorMsg)
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                }

                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)

            // Middle Right HUD: Floating Side Rail
            HStack {
                Spacer()
                SideRailView(
                    trackingMode: cameraController.trackingMode,
                    is3DPitchEnabled: cameraController.is3DPitchEnabled,
                    isSimulating: locationManager.isSimulatingDrive,
                    onOpenLayers: { isShowingLayerSheet = true },
                    onCycleTracking: {
                        cameraController.cycleTrackingMode(
                            userLocation: locationManager.currentLocation,
                            userHeading: locationManager.currentHeadingDegrees
                        )
                    },
                    onTogglePitch: {
                        cameraController.togglePitch(
                            userLocation: locationManager.currentLocation,
                            userHeading: locationManager.currentHeadingDegrees
                        )
                    },
                    onOpenQuickSearch: { isShowingQuickSearch = true },
                    onToggleSimulation: {
                        locationManager.toggleSimulatedDrive(
                            around: cameraController.visibleRegion.center
                        )
                    }
                )
            }
            .padding(.trailing, 14)

            // Bottom HUD: Speedometer, Active Tab Panel, and Custom Tab Bar
            VStack(alignment: .leading, spacing: 12) {
                Spacer()

                HStack(alignment: .bottom) {
                    SpeedometerView(
                        speedMps: locationManager.speedMps,
                        speedLimitKph: activeAlert.camera?.maxspeedKph ?? 50,
                        useMph: useMphUnits
                    )
                    Spacer()
                }

                if selectedTab != .drive {
                    tabPanelContent
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                HStack {
                    Spacer()
                    DriveTabBar(selectedTab: $selectedTab)
                    Spacer()
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
        }
        .sheet(isPresented: $isShowingLayerSheet) {
            LayerPickerSheet(selectedLayer: $cameraController.layerStyle)
        }
        .sheet(isPresented: $isShowingQuickSearch) {
            quickSearchSheet
        }
        .onAppear {
            locationManager.requestWhenInUsePermission()
            cameraService.scheduleFetch(for: cameraController.visibleRegion)
        }
        .onChange(of: locationManager.currentLocation) { _, newLocation in
            guard let newLocation else { return }
            cameraController.syncWithUserMovement(
                location: newLocation,
                heading: locationManager.currentHeadingDegrees
            )
        }
    }

    // MARK: - Map Layer

    private var mapLayer: some View {
        Map(position: $cameraController.cameraPosition) {
            UserAnnotation()

            ForEach(cameraService.cameras) { camera in
                let camAlert = alertLevel(for: camera)

                CameraConeOverlay(camera: camera, alertLevel: camAlert)

                Annotation(
                    camera.type.displayName,
                    coordinate: camera.coordinate,
                    anchor: .center
                ) {
                    CameraMarker(camera: camera, alertLevel: camAlert)
                }
            }
        }
        .mapStyle(cameraController.resolvedMapStyle)
        .mapControls {
            MapScaleView()
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 8)
                .onChanged { _ in
                    cameraController.handleUserPanGesture()
                }
        )
        .onMapCameraChange(frequency: .continuous) { context in
            cameraController.onMapCameraChange(context)
            cameraService.scheduleFetch(for: context.region)
        }
    }

    private func alertLevel(for camera: SpeedCamera) -> AlertLevel {
        guard let userLoc = locationManager.currentLocation else { return .none }
        return CameraAlertEngine.evaluate(
            userCoordinate: userLoc.coordinate,
            userHeadingDegrees: locationManager.currentHeadingDegrees,
            camera: camera
        ).level
    }

    // MARK: - Tab Panels

    @ViewBuilder
    private var tabPanelContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(selectedTab.rawValue)
                    .font(.headline)
                Spacer()
                Button {
                    withAnimation { selectedTab = .drive }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
            }

            switch selectedTab {
            case .drive:
                EmptyView()

            case .cameras:
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(cameraService.cameras) { cam in
                            Button {
                                cameraController.focusOnCoordinate(cam.coordinate)
                            } label: {
                                HStack {
                                    Image(systemName: cam.type.systemImage)
                                        .foregroundStyle( Color.accentColor)
                                    VStack(alignment: .leading) {
                                        Text(cam.type.displayName)
                                            .font(.subheadline.weight(.semibold))
                                        Text("Heading \(Int(cam.headingDegrees))° • Range \(Int(cam.rangeMeters))m")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if cam.isUserReported {
                                        Text("Local")
                                            .font(.caption2.weight(.bold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.orange.opacity(0.2), in: Capsule())
                                    }
                                }
                                .padding(8)
                                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 160)

            case .report:
                VStack(alignment: .leading, spacing: 8) {
                    Text("Report a mobile speed trap or fixed radar at your current GPS position.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Button {
                        let coord = locationManager.currentLocation?.coordinate ?? cameraController.visibleRegion.center
                        cameraService.reportSpeedTrap(
                            at: coord,
                            userHeadingDegrees: locationManager.currentHeadingDegrees
                        )
                        selectedTab = .drive
                    } label: {
                        Label("Drop Speed Trap Here", systemImage: "plus.circle.fill")
                            .font(.subheadline.weight(.bold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(Color.red, in: RoundedRectangle(cornerRadius: 12))
                            .foregroundStyle(.white)
                    }
                }

            case .settings:
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("Use Imperial Units (MPH)", isOn: $useMphUnits)
                        .font(.subheadline)

                    Button(role: .destructive) {
                        cameraService.removeUserReportedCameras()
                    } label: {
                        Label("Reset Reported Cameras", systemImage: "trash")
                            .font(.caption.weight(.semibold))
                    }
                }
            }
        }
        .padding(14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    // MARK: - Permission & Search Views


    private var permissionBanner: some View {
        HStack {
            Image(systemName: "location.slash.fill")
                .foregroundStyle(.yellow)
            Text("Location access denied. Tap 'Demo' on the right rail to simulate driving.")
                .font(.caption)
            Spacer()
        }
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private var quickSearchSheet: some View {
        NavigationStack {
            List(searchResults, id: \.self) { item in
                Button {
                    if let coord = item.placemark.location?.coordinate {
                        cameraController.focusOnCoordinate(coord)
                    }
                    isShowingQuickSearch = false
                } label: {
                    VStack(alignment: .leading) {
                        Text(item.name ?? "Unknown Place")
                            .font(.headline)
                        Text(item.placemark.title ?? "")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .searchable(text: $searchQuery, prompt: "Search road or city")
            .onSubmit(of: .search) {
                Task { await performQuickSearch() }
            }
            .navigationTitle("Quick Search")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close") { isShowingQuickSearch = false }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func performQuickSearch() async {
        guard !searchQuery.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = searchQuery
        request.region = cameraController.visibleRegion
        if let response = try? await MKLocalSearch(request: request).start() {
            searchResults = response.mapItems
        }
    }
}
