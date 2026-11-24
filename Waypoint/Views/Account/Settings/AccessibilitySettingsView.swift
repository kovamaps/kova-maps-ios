import SwiftUI

/// The app's own accessibility switch (haptics), and the iOS settings it follows, shown as they
/// stand so it's clear why the app looks or moves the way it does.
struct AccessibilitySettingsView: View {
    @AppStorage(Preferences.hapticsKey) private var haptics = true
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.legibilityWeight) private var legibilityWeight

    var body: some View {
        Form {
            Section {
                Toggle("Haptics", isOn: $haptics)
                    .onChange(of: haptics) { _, on in if on { Haptics.tap() } }
            } footer: {
                Text("A tap you can feel with each spoken turn, camera alert and some controls, so a cue still registers over road noise.")
            }

            Section {
                LabeledContent("Text Size", value: Self.title(for: dynamicTypeSize))
                LabeledContent("Bold Text", value: legibilityWeight == .bold ? "On" : "Off")
                LabeledContent("Reduce Motion", value: reduceMotion ? "On" : "Off")
                LabeledContent("Reduce Transparency", value: reduceTransparency ? "On" : "Off")
            } header: {
                Text("From iOS")
            } footer: {
                Text("Kova Maps follows these from the Settings app → Accessibility. Larger text grows the cards, banners and labels; Reduce Motion swaps camera flights and glides for quick cuts.")
            }

            Section {
                Button("Open iOS Settings") { SystemSettings.open() }
                    .tint(.settingsAction)
            }
        }
        .navigationTitle("Accessibility")
        .navigationBarTitleDisplayMode(.inline)
    }

    static func title(for size: DynamicTypeSize) -> String {
        switch size {
        case .xSmall: "Extra Small"
        case .small: "Small"
        case .medium: "Medium"
        case .large: "Default"
        case .xLarge: "Large"
        case .xxLarge: "Extra Large"
        case .xxxLarge: "Extra Extra Large"
        case .accessibility1, .accessibility2, .accessibility3, .accessibility4, .accessibility5: "Accessibility Size"
        @unknown default: "Custom"
        }
    }
}
