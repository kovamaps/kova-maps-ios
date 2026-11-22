import SwiftUI

/// How the map looks when you browse it: its type, light, tilt and layers, and the maps kept
/// for offline use.
struct MapSettingsView: View {
    var currentBounds: OfflineMapBounds? = nil

    @AppStorage(Preferences.mapModeKey) private var mapMode = MapMode.explore.rawValue
    @AppStorage(MapLook.storageKey) private var mapLook = MapLook.auto.rawValue
    @AppStorage(Preferences.prefers3DMapKey) private var prefers3DMap = false
    @AppStorage(Preferences.showsTrafficKey) private var showsTraffic = true
    @AppStorage(Preferences.shows3DBuildingsKey) private var shows3DBuildings = true
    @AppStorage(Preferences.showsTreesKey) private var showsTrees = true
    @State private var offline = OfflineMapsService.shared

    var body: some View {
        Form {
            Section {
                Picker("Map Type", selection: $mapMode) {
                    ForEach(MapMode.allCases) { Text($0.title).tag($0.rawValue) }
                }
                Picker("Appearance", selection: $mapLook) {
                    ForEach(MapLook.allCases) { Label($0.title, systemImage: $0.symbol).tag($0.rawValue) }
                }
                Picker("Opens In", selection: $prefers3DMap) {
                    Text("2D").tag(false)
                    Text("3D").tag(true)
                }
            } header: {
                Text("Map")
            } footer: {
                Text("Auto follows your phone's light or dark appearance; the others keep the map at that time of day. Opens In is how the map starts and what it returns to after a trip; the 2D/3D button still changes it any time.")
            }

            Section {
                Toggle("Traffic", isOn: $showsTraffic)
                Toggle("3D Buildings", isOn: $shows3DBuildings)
                Toggle("Trees", isOn: $showsTrees)
            } header: {
                Text("Layers")
            } footer: {
                Text("Traffic colours the roads on the phone's Driving map and during a drive. 3D Buildings and Trees apply on the phone and in CarPlay; turning them off can save battery on older phones.")
            }

            Section {
                NavigationLink {
                    OfflineMapsSection(currentBounds: currentBounds)
                } label: {
                    LabeledContent("Offline Maps", value: offlineSummary)
                }
            } footer: {
                Text("Download an area to keep its map when you lose signal.")
            }
        }
        .navigationTitle("Map")
        .navigationBarTitleDisplayMode(.inline)
        .task { await offline.refresh() }
    }

    private var offlineSummary: String {
        let regions = offline.regions
        guard !regions.isEmpty else { return "None" }
        let bytes = regions.reduce(Int64(0)) { $0 + Int64(clamping: $1.size) }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// What the car screen shows. Route options, the voice, the speed limit, lane guidance, alerts
/// and Auto-Zoom follow Navigation & Voice, so the phone and the car never disagree.
struct CarPlaySettingsView: View {
    @AppStorage(Preferences.carShowsSpeedKey) private var carShowsSpeed = true
    @AppStorage(Preferences.showsSpeedLimitKey) private var showsSpeedLimit = true
    @AppStorage(CarScreenDetail.key) private var carScreenDetail = false

    var body: some View {
        Form {
            Section {
                Toggle("Speed Limit", isOn: $showsSpeedLimit)
                Toggle("Current Speed", isOn: $carShowsSpeed)
            } header: {
                Text("While Driving")
            } footer: {
                Text("Shown in the corner of the car's map. Speed Limit is the same switch as on the phone.")
            }

            Section {
                Toggle("Trees and Wider Roads", isOn: $carScreenDetail)
            } header: {
                Text("Experimental")
            } footer: {
                Text("Adds Kova's own planted trees and widened roads to the car screen. Still being tried in real cars; takes effect the next time CarPlay connects.")
            }

            Section {
                NavigationLink("Navigation & Voice") { NavigationSettingsView() }
            } footer: {
                Text("Voice, route options, lane guidance, camera and toll alerts and Auto-Zoom are shared with the phone, as are 3D Buildings and Trees in Settings → Map. The 3D buildings and trees take effect when the car's map next redraws its style (on connecting, or at the switch between day and night).")
            }
        }
        .navigationTitle("CarPlay")
        .navigationBarTitleDisplayMode(.inline)
    }
}
