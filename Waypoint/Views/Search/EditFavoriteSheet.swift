import SwiftUI

/// Lets the user rename a saved place and give it a custom pin emoji/color instead of the
/// auto-derived `PlaceCategoryIcon` look every favorite starts with.
struct EditFavoriteSheet: View {
    let favorite: FavoritePlace
    let onSave: (_ title: String, _ emoji: String?, _ colorHex: String?, _ role: FavoritePlace.Role?) -> Void

    @State private var title: String
    @State private var emoji: String
    @State private var color: Color
    /// Set once the person moves the colour picker. Until then the sheet saves the colour the
    /// favorite already had (nil for the default tint), never the picker's resolved default.
    @State private var pickedColor = false
    @State private var role: FavoritePlace.Role?
    @Environment(\.dismiss) private var dismiss

    private static let presetEmoji = [
        "📍", "⭐️", "❤️", "🏠", "🏢", "🎓",
        "☕️", "🍕", "🛒", "⛽️", "🅿️", "🏋️",
        "🏖️", "✈️", "🏥", "🐾",
    ]
    private static let columns = Array(repeating: GridItem(.flexible()), count: 6)

    init(favorite: FavoritePlace, onSave: @escaping (_ title: String, _ emoji: String?, _ colorHex: String?, _ role: FavoritePlace.Role?) -> Void) {
        self.favorite = favorite
        self.onSave = onSave
        _title = State(initialValue: favorite.displayTitle)
        _role = State(initialValue: favorite.role)
        _emoji = State(initialValue: favorite.emoji ?? "")
        _color = State(initialValue: Color(hex: favorite.colorHex) ?? PlaceCategoryIcon.icon(for: favorite.title).color)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    TextField(favorite.title, text: $title)
                        .accessibilityIdentifier("editFavoriteTitleField")
                }

                Section {
                    Picker("Shortcut", selection: $role) {
                        Text("None").tag(FavoritePlace.Role?.none)
                        ForEach(FavoritePlace.Role.allCases) { candidate in
                            Label(candidate.title, systemImage: candidate.symbol).tag(Optional(candidate))
                        }
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text("Shortcut")
                } footer: {
                    Text("Home and Work get a button in CarPlay and work with Siri: \"Take me home with Kova Maps.\"")
                }

                Section("Pin") {
                    HStack(spacing: 14) {
                        ZStack {
                            Circle().fill(color.gradient).frame(width: 44, height: 44)
                            if emoji.isEmpty {
                                Image(systemName: PlaceCategoryIcon.icon(for: favorite.title).symbol)
                                    .foregroundStyle(.white)
                            } else {
                                Text(emoji).font(.title3)
                            }
                        }
                        TextField("Emoji (optional)", text: $emoji)
                            .onChange(of: emoji) { _, newValue in
                                // Only one glyph makes sense on a pin — keep the last one typed.
                                if let last = newValue.last { emoji = String(last) } else { emoji = "" }
                            }
                        Spacer()
                        ColorPicker("", selection: Binding(get: { color }, set: { color = $0; pickedColor = true }),
                                    supportsOpacity: false)
                            .labelsHidden()
                    }
                    LazyVGrid(columns: Self.columns, spacing: 10) {
                        ForEach(Self.presetEmoji, id: \.self) { candidate in
                            Button {
                                emoji = candidate
                            } label: {
                                Text(candidate)
                                    .font(.title2)
                                    .frame(maxWidth: .infinity, minHeight: 36)
                                    .background(
                                        emoji == candidate ? Color.accentColor.opacity(0.2) : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 8)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                    if !emoji.isEmpty {
                        Button("Clear Emoji", role: .destructive) { emoji = "" }
                    }
                }
            }
            .navigationTitle("Edit Place")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let colorHex = Self.savedColorHex(picked: pickedColor ? color.hexString : nil, favorite: favorite)
                        onSave(title, emoji.isEmpty ? nil : emoji, colorHex, role)
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium])
    }

    /// The colour to save: the one picked (`picked`), else the one the favorite already had. Nil
    /// when that is only the title's default tint (`FavoritePlace.customColorHex`): a system
    /// default resolves to another hex in dark mode, so saving it would read as a custom colour
    /// that conflicts with the same favorite saved in the other appearance.
    static func savedColorHex(picked: String?, favorite: FavoritePlace) -> String? {
        var saved = favorite
        if let picked { saved.colorHex = picked }
        return saved.customColorHex
    }
}
