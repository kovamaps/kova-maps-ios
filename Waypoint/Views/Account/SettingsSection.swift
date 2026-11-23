import SwiftUI
import UIKit

/// The settings part of the Profile sheet: Home and Work, then one row per settings page, laid
/// out the way the Settings app and Apple Maps' own settings are. Every page binds straight to
/// the `UserDefaults` keys `Preferences` reads, so there is no model object to keep in step.
struct SettingsSection: View {
    var favorites: FavoritesStore
    var recents: RecentSearchesStore? = nil
    var currentBounds: OfflineMapBounds? = nil

    var body: some View {
        Section("Home & Work") {
            shortcutRow(.home)
            shortcutRow(.work)
        }

        Section {
            NavigationLink { NavigationSettingsView() } label: {
                SettingsIconLabel("Navigation & Voice", symbol: "location.fill", tint: .blue)
            }
            .accessibilityIdentifier("settingsNavigationRow")
            NavigationLink { MapSettingsView(currentBounds: currentBounds) } label: {
                SettingsIconLabel("Map", symbol: "map.fill", tint: .green)
            }
            .accessibilityIdentifier("settingsMapRow")
            NavigationLink { CarPlaySettingsView() } label: {
                SettingsIconLabel("CarPlay", symbol: "car.fill", tint: .teal)
            }
            .accessibilityIdentifier("settingsCarPlayRow")
            NavigationLink { NotificationSettingsView() } label: {
                SettingsIconLabel("Notifications", symbol: "bell.badge.fill", tint: .red)
            }
            .accessibilityIdentifier("settingsNotificationsRow")
            NavigationLink { PrivacySettingsView(recents: recents) } label: {
                SettingsIconLabel("Privacy & Data", symbol: "hand.raised.fill", tint: .indigo)
            }
            .accessibilityIdentifier("settingsPrivacyRow")
            NavigationLink { AccessibilitySettingsView() } label: {
                SettingsIconLabel("Accessibility", symbol: "accessibility", tint: .cyan)
            }
            .accessibilityIdentifier("settingsAccessibilityRow")
        } header: {
            Text("Settings")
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

extension Color {
    /// Action text on the settings pages (Play Sample, Open iOS Settings, web links). The app's
    /// teal in light mode, 4.6:1 on a white row; in dark mode that teal is about 3:1 on a sheet's
    /// grouped rows, so a lighter teal there, about 5.5:1.
    static let settingsAction = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.184, green: 0.690, blue: 0.800, alpha: 1)
            : UIColor(red: 0.055, green: 0.502, blue: 0.612, alpha: 1)
    })
}

/// A settings row title with its symbol on a coloured rounded square, as the Settings app draws
/// them. The square scales with Dynamic Type.
struct SettingsIconLabel: View {
    let title: String
    let symbol: String
    let tint: Color
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 29

    init(_ title: String, symbol: String, tint: Color) {
        self.title = title
        self.symbol = symbol
        self.tint = tint
    }

    var body: some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: symbol)
                .font(.system(size: size * 0.55, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(tint.gradient, in: RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
                .accessibilityHidden(true)
        }
    }
}
