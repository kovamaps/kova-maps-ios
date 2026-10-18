import MapKit
import SwiftUI

/// The selected floor, drawn the way Apple Maps draws a venue: a lighter footprint, rooms tinted
/// by what's in them, an icon and name for every place there's room to label at this zoom, dots
/// for the rest, and yellow gate tags at airports.
struct IndoorMapLayers: MapContent {
    let features: [IndoorFeature]
    /// Places with an icon and a name — already thinned to what fits (`IndoorViewModel.declutter`).
    let badges: [IndoorPOI]
    let dots: [IndoorPOI]
    var roomCategories: [Int64: IndoorPOI.Category] = [:]
    let isDark: Bool
    var onSelect: @MainActor (IndoorPOI) -> Void = { _ in }

    private var areas: [IndoorFeature] {
        // Big spaces first so rooms drawn on top of a concourse stay visible.
        features.filter(\.isArea).sorted { Self.order($0.kind) < Self.order($1.kind) }
    }
    private var lines: [IndoorFeature] { features.filter { !$0.isArea && $0.coordinates.count > 1 } }
    /// Caps keep a whole-terminal view responsive; declutter already keeps badges to what fits.
    private var shownDots: [IndoorPOI] { Array(dots.filter { $0.category != .gate }.prefix(250)) }
    private var places: [IndoorPOI] { Array(badges.filter { $0.category != .gate }.prefix(120)) }
    private var gates: [IndoorPOI] { Array(badges.filter { $0.category == .gate }.prefix(40)) }

    var body: some MapContent {
        ForEach(areas, id: \.id) { feature in
            MapPolygon(coordinates: feature.coordinates)
                .foregroundStyle(Color(fill(for: feature)))
                .stroke(Color(outline), lineWidth: 0.75)
        }
        ForEach(lines, id: \.id) { feature in
            MapPolyline(coordinates: feature.coordinates)
                .stroke(
                    feature.kind == .stairs ? Color.orange.opacity(0.8) : Color(outline),
                    lineWidth: feature.kind == .wall ? 1 : 2
                )
        }
        ForEach(shownDots, id: \.id) { poi in
            Annotation("", coordinate: poi.coordinate, anchor: .center) {
                Button { onSelect(poi) } label: {
                    Circle()
                        .fill(IndoorPOIStyle.color(for: poi.category))
                        .frame(width: 9, height: 9)
                        .overlay(Circle().stroke(.white.opacity(0.85), lineWidth: 1))
                        .padding(8)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(poi.name)
            }
            .annotationTitles(.hidden)
        }
        ForEach(places, id: \.id) { poi in
            // Anchored on the icon, with the name hanging below it, as Apple does.
            Annotation("", coordinate: poi.coordinate, anchor: .top) {
                Button { onSelect(poi) } label: { IndoorPOIBadge(poi: poi) }.buttonStyle(.plain)
            }
            .annotationTitles(.hidden)
        }
        ForEach(gates, id: \.id) { poi in
            Annotation("", coordinate: poi.coordinate, anchor: .center) {
                Button { onSelect(poi) } label: { IndoorGateTag(name: poi.name) }.buttonStyle(.plain)
            }
            .annotationTitles(.hidden)
        }
    }

    private static func order(_ kind: IndoorFeature.Kind) -> Int {
        switch kind {
        case .footprint: -1
        case .area: 0
        case .corridor: 1
        case .room: 2
        case .shop, .amenity, .gate: 3
        case .stairs, .wall: 4
        }
    }

    /// Apple's venue palette: slate in dark mode, pale grey in light, corridors a step lighter
    /// than the rooms that open off them.
    private func fill(for feature: IndoorFeature) -> UIColor {
        if let category = roomCategories[feature.id], let tint = Self.roomTint(category, isDark: isDark) { return tint }
        return fill(for: feature.kind)
    }

    /// Apple's room tints: pale orange for food, pale yellow for shops, pale blue for restrooms.
    private static func roomTint(_ category: IndoorPOI.Category, isDark: Bool) -> UIColor? {
        switch (category, isDark) {
        case (.food, false): UIColor(red: 1.00, green: 0.90, blue: 0.82, alpha: 0.97)
        case (.shop, false): UIColor(red: 1.00, green: 0.95, blue: 0.80, alpha: 0.97)
        case (.restroom, false): UIColor(red: 0.88, green: 0.92, blue: 1.00, alpha: 0.97)
        case (.food, true): UIColor(red: 0.52, green: 0.42, blue: 0.40, alpha: 0.95)
        case (.shop, true): UIColor(red: 0.50, green: 0.47, blue: 0.40, alpha: 0.95)
        case (.restroom, true): UIColor(red: 0.38, green: 0.45, blue: 0.62, alpha: 0.95)
        default: nil
        }
    }

    private func fill(for kind: IndoorFeature.Kind) -> UIColor {
        if isDark {
            switch kind {
            case .footprint: return UIColor(red: 0.34, green: 0.39, blue: 0.51, alpha: 0.95)
            case .corridor: return UIColor(red: 0.47, green: 0.52, blue: 0.64, alpha: 0.95)
            case .area: return UIColor(red: 0.40, green: 0.45, blue: 0.57, alpha: 0.95)
            case .shop, .amenity: return UIColor(red: 0.36, green: 0.41, blue: 0.53, alpha: 0.95)
            default: return UIColor(red: 0.37, green: 0.42, blue: 0.54, alpha: 0.95)
            }
        }
        switch kind {
        case .footprint: return UIColor(red: 0.95, green: 0.95, blue: 0.96, alpha: 0.97)
        case .corridor: return UIColor(white: 0.99, alpha: 0.97)
        case .area: return UIColor(red: 0.93, green: 0.93, blue: 0.95, alpha: 0.97)
        case .shop, .amenity: return UIColor(red: 0.90, green: 0.90, blue: 0.92, alpha: 0.97)
        default: return UIColor(red: 0.91, green: 0.91, blue: 0.93, alpha: 0.97)
        }
    }

    private var outline: UIColor {
        isDark ? UIColor(red: 0.62, green: 0.67, blue: 0.78, alpha: 1) : UIColor(white: 0.72, alpha: 1)
    }
}

enum IndoorPOIStyle {
    static func color(for category: IndoorPOI.Category) -> Color {
        switch category {
        case .food: Color(red: 0.96, green: 0.48, blue: 0.20)
        case .shop: Color(red: 0.95, green: 0.74, blue: 0.16)
        case .restroom: Color(red: 0.36, green: 0.55, blue: 0.94)
        case .transit: Color(red: 0.20, green: 0.45, blue: 0.95)
        case .gate: Color(red: 0.98, green: 0.80, blue: 0.10)
        case .info: Color(red: 0.25, green: 0.55, blue: 0.95)
        case .service, .other: Color(white: 0.6)
        }
    }

    /// Name colour: a darker shade of the icon's, as Apple tints place names by category.
    static func labelColor(for category: IndoorPOI.Category, isDark: Bool) -> Color {
        if isDark {
            switch category {
            case .food: return Color(red: 1.0, green: 0.68, blue: 0.45)
            case .shop: return Color(red: 1.0, green: 0.84, blue: 0.40)
            default: return Color(white: 0.92)
            }
        }
        switch category {
        case .food: return Color(red: 0.78, green: 0.33, blue: 0.08)
        case .shop: return Color(red: 0.62, green: 0.45, blue: 0.0)
        case .transit, .restroom, .info: return Color(red: 0.12, green: 0.36, blue: 0.80)
        default: return Color(white: 0.3)
        }
    }

    static func symbol(for poi: IndoorPOI) -> String {
        switch poi.category {
        case .food:
            let name = poi.name.lowercased()
            if name.contains("coffee") || name.contains("starbucks") || name.contains("dunkin") || name.contains("cafe") {
                return "cup.and.saucer.fill"
            }
            return "fork.knife"
        case .shop: return "bag.fill"
        case .restroom: return "figure.dress.line.vertical.figure"
        case .transit: return "tram.fill"
        case .gate: return "airplane"
        case .info: return "info"
        case .service, .other: return "circle.fill"
        }
    }
}

/// Apple's place badge: a coloured disc with a white glyph, the name underneath in the
/// category's colour, wrapping to two short lines rather than running across the neighbours.
struct IndoorPOIBadge: View {
    let poi: IndoorPOI
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 2) {
            Image(systemName: IndoorPOIStyle.symbol(for: poi))
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(IndoorPOIStyle.color(for: poi.category), in: Circle())
                .overlay(Circle().stroke(.white, lineWidth: 1.5))
                .shadow(color: .black.opacity(0.2), radius: 1, y: 0.5)
            Text(poi.name)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(IndoorPOIStyle.labelColor(for: poi.category, isDark: colorScheme == .dark))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .frame(maxWidth: 96)
                .shadow(color: Color(.systemBackground), radius: 1)
                .shadow(color: Color(.systemBackground), radius: 1)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(poi.name)
    }
}

/// Airport gate tag — the yellow "B20" label.
struct IndoorGateTag: View {
    let name: String

    var body: some View {
        Text(name)
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(.black)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(IndoorPOIStyle.color(for: .gate), in: RoundedRectangle(cornerRadius: 4))
            .fixedSize()
    }
}

/// Apple's floor control: one round button showing the current floor. Tapping it opens the
/// floors as a column in place — highest on top — and picking one closes it again.
struct IndoorFloorButton: View {
    let levels: [IndoorLevel]
    @Binding var selected: Double?
    @State private var isExpanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var currentLabel: String { selected.map { IndoorLevel(value: $0).label } ?? "–" }

    var body: some View {
        Group {
            if isExpanded {
                ScrollView {
                VStack(spacing: 2) {
                    ForEach(levels.reversed()) { level in
                        let isSelected = level.value == selected
                        Button {
                            Haptics.select()
                            selected = level.value
                            isExpanded = false
                        } label: {
                            Text(level.label)
                                .font(.system(size: 16, weight: .semibold, design: .rounded))
                                .foregroundStyle(isSelected ? Color.white : Color.primary)
                                .frame(width: 44, height: 44)
                                .background(isSelected ? Color.accentColor : Color.clear, in: Circle())
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Floor \(level.label)")
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                        .accessibilityIdentifier("indoorLevel-\(level.label)")
                    }
                }
                }
                .frame(width: 52, height: CGFloat(min(levels.count, 6)) * 46)
                .defaultScrollAnchor(.bottom)
                .padding(4)
                .glassEffect(.regular, in: Capsule())
                .transition(.scale(scale: 0.6, anchor: .bottom).combined(with: .opacity))
            } else {
                Button {
                    Haptics.tap()
                    isExpanded = true
                } label: {
                    Text(currentLabel)
                        .font(.system(size: 17, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary)
                        .frame(width: 48, height: 48)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: Circle())
                .accessibilityLabel("Floor \(currentLabel)")
                .accessibilityHint("Shows the other floors")
                .accessibilityIdentifier("indoorFloorButton")
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: isExpanded)
        // A different venue, or leaving one, shouldn't reopen on a stale list.
        .onChange(of: levels) { _, _ in isExpanded = false }
    }
}

/// Apple's "Browse JFK": opens the venue's directory.
struct IndoorBrowseButton: View {
    let venueName: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text("Browse \(Self.shortName(venueName))")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 16)
                .frame(height: 44)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Capsule())
        .accessibilityIdentifier("indoorBrowseButton")
    }

    /// "John F. Kennedy International Airport Terminal 4" reads as "Terminal 4", the way Apple
    /// shortens a venue to the part that tells it apart.
    static func shortName(_ name: String) -> String {
        // "World Trade Center Transportation Hub - Oculus" → "Oculus": OSM puts the familiar
        // name after the dash.
        for separator in [" - ", " – ", " — "] where name.contains(separator) {
            if let tail = name.components(separatedBy: separator).last?.trimmingCharacters(in: .whitespaces), !tail.isEmpty {
                return tail
            }
        }
        if let range = name.range(of: "Terminal ", options: .backwards) { return String(name[range.lowerBound...]) }
        return name.count > 24 ? String(name.prefix(22)) + "…" : name
    }
}

/// The venue's directory: places grouped like Apple's (Food & Drink, Shops, …), searchable, each
/// with its floor. Picking one switches to that floor and flies the map there.
struct IndoorDirectoryView: View {
    let venueName: String
    let pois: [IndoorPOI]
    let onSelect: (IndoorPOI) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var grouped: [(IndoorPOI.Category, [IndoorPOI])] {
        let matching = pois.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }
        return IndoorPOI.Category.allCases.compactMap { category in
            let items = matching.filter { $0.category == category }
                .sorted { $0.name < $1.name }
            return items.isEmpty ? nil : (category, items)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(grouped, id: \.0) { category, items in
                    Section(category.title) {
                        ForEach(items) { poi in
                            Button {
                                onSelect(poi)
                                dismiss()
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: IndoorPOIStyle.symbol(for: poi))
                                        .font(.system(size: 13, weight: .bold))
                                        .foregroundStyle(.white)
                                        .frame(width: 30, height: 30)
                                        .background(IndoorPOIStyle.color(for: poi.category), in: Circle())
                                    Text(poi.name).foregroundStyle(.primary)
                                    Spacer()
                                    Text(poi.floors.isEmpty ? "Floor not mapped" : "Floor " + poi.floors.map { IndoorLevel(value: $0).label }.joined(separator: ", "))
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                                .contentShape(Rectangle())
                            }
                            // Plain, or List tints the whole row like a link and swallows the tap.
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("indoorDirectoryRow")
                        }
                    }
                }
                // ODbL asks for visible credit wherever the floor plans are shown.
                Section {
                } footer: {
                    Text("Floor plans © OpenStreetMap contributors. Places from Apple Maps.")
                        .font(.footnote)
                }
            }
            .searchable(text: $query, prompt: "Search \(IndoorBrowseButton.shortName(venueName))")
            .navigationTitle(venueName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
