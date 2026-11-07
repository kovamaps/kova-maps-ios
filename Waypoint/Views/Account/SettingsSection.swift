import SwiftUI

/// The settings rows in the Profile sheet. Each binds straight to the `UserDefaults` key that
/// `Preferences` reads, so there's no model object to keep in step.
struct SettingsSection: View {
    var favorites: FavoritesStore

    @AppStorage(Preferences.distanceUnitKey) private var distanceUnit = DistanceUnit.automatic.rawValue
    @AppStorage(Preferences.temperatureUnitKey) private var temperatureUnit = TemperatureUnit.automatic.rawValue
    @AppStorage(MapLook.storageKey) private var mapLook = MapLook.auto.rawValue
    @AppStorage(Preferences.avoidTollsKey) private var avoidTolls = false
    @AppStorage(Preferences.avoidHighwaysKey) private var avoidHighways = false
    @AppStorage(Preferences.voiceMutedKey) private var voiceMuted = false
    @AppStorage(ParkedCarStore.rememberParkingKey) private var rememberParking = true
    private let parkedCar = ParkedCarStore.shared

    var body: some View {
        Section("Home & Work") {
            shortcutRow(.home)
            shortcutRow(.work)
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
        } header: {
            Text("Map")
        } footer: {
            Text("Automatic follows your phone's region: miles and mph in the US, kilometres and km/h elsewhere.")
        }

        Section {
            Toggle("Avoid Tolls", isOn: $avoidTolls)
            Toggle("Avoid Highways", isOn: $avoidHighways)
            Toggle("Spoken Directions", isOn: Binding(get: { !voiceMuted }, set: { voiceMuted = !$0 }))
            Toggle("Remember Where I Park", isOn: $rememberParking)
            if let car = parkedCar.parkedCar {
                Button(role: .destructive) { parkedCar.forget() } label: {
                    LabeledContent("Forget Parked Car", value: car.parkedText)
                }
            }
        } header: {
            Text("Driving")
        } footer: {
            Text("Starting choices for new routes; you can still change them on each route's Options menu. When a drive ends, Waypoint pins where you parked so you can walk back to it.")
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
