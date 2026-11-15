import SwiftUI

/// The settings rows in the Profile sheet. Each binds straight to the `UserDefaults` key that
/// `Preferences` reads, so there's no model object to keep in step.
struct SettingsSection: View {
    var favorites: FavoritesStore
    var currentBounds: OfflineMapBounds? = nil

    @AppStorage(Preferences.distanceUnitKey) private var distanceUnit = DistanceUnit.automatic.rawValue
    @AppStorage(Preferences.temperatureUnitKey) private var temperatureUnit = TemperatureUnit.automatic.rawValue
    @AppStorage(MapLook.storageKey) private var mapLook = MapLook.auto.rawValue
    @AppStorage(Preferences.avoidTollsKey) private var avoidTolls = false
    @AppStorage(Preferences.avoidHighwaysKey) private var avoidHighways = false
    @AppStorage(Preferences.voiceMutedKey) private var voiceMuted = false
    @AppStorage(Preferences.speedCameraAlertsKey) private var speedCameraAlerts = true
    @AppStorage(ParkedCarStore.rememberParkingKey) private var rememberParking = true
    @AppStorage(Preferences.preferredTravelModeKey) private var preferredTravelMode = DirectionsViewModel.Mode.automobile.rawValue
    @AppStorage(Preferences.showsSpeedLimitKey) private var showsSpeedLimit = true
    @AppStorage(Preferences.navigationNorthUpKey) private var navigationNorthUp = false
    @AppStorage(CarScreenDetail.key) private var carScreenDetail = false
    @AppStorage(Preferences.keepsScreenAwakeKey) private var keepsScreenAwake = true
    @AppStorage(Preferences.showsTrafficKey) private var showsTraffic = true
    @AppStorage(Preferences.prefers3DMapKey) private var prefers3DMap = false
    @State private var isConfirmingClearRecents = false
    var recents: RecentSearchesStore? = nil
    private let parkedCar = ParkedCarStore.shared

    var body: some View {
        Section("Home & Work") {
            shortcutRow(.home)
            shortcutRow(.work)
        }

        Section {
            Picker("Preferred Travel", selection: $preferredTravelMode) {
                ForEach(DirectionsViewModel.Mode.allCases, id: \.rawValue) { mode in
                    Label(mode.label, systemImage: mode.symbolName).tag(mode.rawValue)
                }
            }
        } header: {
            Text("Directions")
        } footer: {
            Text("Which way to travel the directions card opens with.")
        }

        Section {
            Picker("Distances", selection: $distanceUnit) {
                ForEach(DistanceUnit.allCases) { Text($0.title).tag($0.rawValue) }
            }
            .accessibilityIdentifier("distanceUnitPicker")
            Picker("Temperature", selection: $temperatureUnit) {
                ForEach(TemperatureUnit.allCases) { Text($0.title).tag($0.rawValue) }
            }
            Picker("Map Light", selection: $mapLook) {
                ForEach(MapLook.allCases) { Label($0.title, systemImage: $0.symbol).tag($0.rawValue) }
            }
            Picker("Map View", selection: $prefers3DMap) {
                Text("2D").tag(false)
                Text("3D").tag(true)
            }
            Toggle("Show Traffic", isOn: $showsTraffic)
            NavigationLink("Offline Maps") { OfflineMapsSection(currentBounds: currentBounds) }
        } header: {
            Text("Map")
        } footer: {
            Text("Map View is how the map opens and what it returns to after a trip; the 2D/3D button and a two-finger drag still change it any time. Automatic follows your phone's region: miles and mph in the US, kilometres and km/h elsewhere.")
        }

        Section {
            Toggle("Avoid Tolls", isOn: $avoidTolls)
            Toggle("Avoid Highways", isOn: $avoidHighways)
            Picker("Voice Guidance", selection: $voiceMuted) {
                Label("On", systemImage: "speaker.wave.2.fill").tag(false)
                Label("Off", systemImage: "speaker.slash.fill").tag(true)
            }
            Toggle("Show Speed Limit", isOn: $showsSpeedLimit)
            Toggle("Speed Camera Alerts", isOn: $speedCameraAlerts)
            Toggle("Keep Map North Up", isOn: $navigationNorthUp)
            Toggle("Keep Screen Awake", isOn: $keepsScreenAwake)
            Toggle("Trees and Wider Roads in the Car (Testing)", isOn: $carScreenDetail)
            Toggle("Remember Where I Park", isOn: $rememberParking)
            if let car = parkedCar.parkedCar {
                Button(role: .destructive) { parkedCar.forget() } label: {
                    LabeledContent("Forget Parked Car", value: car.parkedText)
                }
            }
        } header: {
            Text("Driving")
        } footer: {
            Text("How every trip starts: voice on or off, tolls and highways. The speaker button and the Options menu on a trip change it for that trip only. When a drive ends, Kova Maps pins where you parked so you can walk back to it.")
        }

        historySection
    }

    @ViewBuilder
    private var historySection: some View {
        if let recents {
            Section("History") {
                Button("Clear Recent Searches", role: .destructive) { isConfirmingClearRecents = true }
                    .disabled(recents.recents.isEmpty)
                    .confirmationDialog("Clear recent searches?", isPresented: $isConfirmingClearRecents, titleVisibility: .visible) {
                        Button("Clear \(recents.recents.count) Recent\(recents.recents.count == 1 ? "" : "s")", role: .destructive) {
                            recents.clear()
                        }
                    }
            }
        }
    }

    /// One row per shortcut, showing which saved place holds it. The menu lists every favorite, so
    /// Home can be set here without first finding the place again on the map.
    private func shortcutRow(_ role: FavoritePlace.Role) -> some View {
        let current = favorites.favorite(with: role)
        return Menu {
            ForEach(favorites.favorites) { favorite in
                Button {
                    favorites.setRole(role, for: favorite)
                } label: {
                    if favorite.id == current?.id {
                        Label(favorite.displayTitle, systemImage: "checkmark")
                    } else {
                        Text(favorite.displayTitle)
                    }
                }
            }
            if current != nil {
                Divider()
                Button("Clear \(role.title)", role: .destructive) { favorites.setRole(role, for: nil) }
            }
        } label: {
            HStack {
                Label(role.title, systemImage: role.symbol)
                    .foregroundStyle(.primary)
                Spacer()
                Text(current?.title ?? (favorites.favorites.isEmpty ? "Save a place first" : "Choose"))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .disabled(favorites.favorites.isEmpty)
        .accessibilityIdentifier("\(role.rawValue)ShortcutRow")
    }
}
