import MapboxMaps
import SwiftUI

/// The selected floor, drawn the way Apple Maps draws a venue: a lighter footprint, thin room
/// outlines, category-coloured dots for most places, and icon badges with names for the ones
/// people look for — food, shops, stations — plus yellow gate tags at airports.
struct IndoorMapLayers: MapboxMaps.MapContent {
    let features: [IndoorFeature]
    /// Places with an icon and a name — already thinned to what fits (`IndoorViewModel.declutter`).
    let badges: [IndoorPOI]
    let dots: [IndoorPOI]
    let isDark: Bool
    var onSelect: @MainActor @Sendable (IndoorPOI) -> Void = { _ in }

    private var areas: [IndoorFeature] {
        // Big spaces first so rooms drawn on top of a concourse stay visible.
        features.filter(\.isArea).sorted { Self.order($0.kind) < Self.order($1.kind) }
    }
    private var lines: [IndoorFeature] { features.filter { !$0.isArea && $0.coordinates.count > 1 } }
    private var shownDots: [IndoorPOI] { Array(dots.filter { $0.category != .gate }.prefix(250)) }
    /// Mapbox also hides badges that collide, so this only caps the work, not what's legible.
    private var places: [IndoorPOI] { Array(badges.filter { $0.category != .gate }.prefix(120)) }
    private var gates: [IndoorPOI] { Array(badges.filter { $0.category == .gate }.prefix(80)) }

    var body: some MapboxMaps.MapContent {
        let select = onSelect
        PolygonAnnotationGroup(areas) { feature in
            PolygonAnnotation(polygon: Polygon([feature.coordinates]))
                .fillColor(fill(for: feature.kind))
                .fillOutlineColor(outline)
        }
        // Unlit, like the route line: Standard's night lighting otherwise turns the floor plan
        // nearly black.
        .fillEmissiveStrength(1)
        .slot(.top)

        PolylineAnnotationGroup(lines) { feature in
            PolylineAnnotation(lineCoordinates: feature.coordinates)
                .lineColor(feature.kind == .stairs ? UIColor.systemOrange.withAlphaComponent(0.8) : outline)
                .lineWidth(feature.kind == .wall ? 1 : 2)
                .lineEmissiveStrength(1)
        }
        .lineCap(.round)
        .slot(.top)

        CircleAnnotationGroup(shownDots) { poi in
            CircleAnnotation(centerCoordinate: poi.coordinate)
                .circleColor(UIColor(IndoorPOIStyle.color(for: poi.category)))
                .circleRadius(4.5)
                .circleStrokeColor(UIColor.white.withAlphaComponent(0.85))
                .circleStrokeWidth(1)
                .onTapGesture { _ in
                    Task { @MainActor in select(poi) }
                    return true
                }
        }
        .circleEmissiveStrength(1)
        .slot(.top)

        ForEvery(places) { poi in
            MapViewAnnotation(coordinate: poi.coordinate) {
                Button { select(poi) } label: { IndoorPOIBadge(poi: poi) }.buttonStyle(.plain)
            }
            .allowOverlap(false)
            .priority(10)
        }
        ForEvery(gates) { poi in
            MapViewAnnotation(coordinate: poi.coordinate) {
                Button { select(poi) } label: { IndoorGateTag(name: poi.name, isFloorKnown: !poi.floors.isEmpty) }.buttonStyle(.plain)
            }
            .allowOverlap(false)
            .priority(8)
        }
    }

    private static func order(_ kind: IndoorFeature.Kind) -> Int {
        switch kind {
        case .footprint, .landside: -1
        case .area: 0
        case .corridor: 1
        case .room: 2
        case .shop, .amenity, .gate: 3
        case .stairs, .wall: 4
        }
    }

    /// Apple's venue palette: slate in dark mode, pale grey in light, corridors a step lighter
    /// than the rooms that open off them.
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
        case .attraction: Color(red: 0.69, green: 0.32, blue: 0.87)
        case .lounge: Color(red: 0.58, green: 0.40, blue: 0.86)
        case .restroom: Color(red: 0.36, green: 0.55, blue: 0.94)
        case .transit: Color(red: 0.20, green: 0.45, blue: 0.95)
        case .ground: Color(red: 0.10, green: 0.62, blue: 0.60)
        case .parking: Color(red: 0.24, green: 0.48, blue: 0.86)
        case .checkIn: Color(red: 0.30, green: 0.50, blue: 0.78)
        case .security: Color(red: 0.86, green: 0.30, blue: 0.34)
        case .baggage: Color(red: 0.55, green: 0.45, blue: 0.35)
        case .gate: Color(red: 0.98, green: 0.80, blue: 0.10)
        case .info: Color(red: 0.25, green: 0.55, blue: 0.95)
        case .service, .other: Color(white: 0.6)
        }
    }

    static func symbol(for poi: IndoorPOI) -> String {
        let name = poi.name.lowercased()
        let hint = (poi.hint ?? "").replacingOccurrences(of: "MKPOICategory", with: "").lowercased()
        func has(_ words: String...) -> Bool { words.contains { name.contains($0) || hint == $0 } }
        switch poi.category {
        case .food:
            if has("lounge", "bar", "pub", "nightlife", "brewery", "winery", "wine", "cocktail") { return "wineglass.fill" }
            if has("coffee", "starbucks", "dunkin", "cafe", "café", "espresso", "tea") { return "cup.and.saucer.fill" }
            if has("mcdonald", "burger", "shake shack", "wendy", "fast_food", "chick") { return "takeoutbag.and.cup.and.straw.fill" }
            if has("bakery", "bagel", "pastry", "donut") { return "birthday.cake.fill" }
            if has("ice cream", "gelato", "ice_cream") { return "snowflake" }
            return "fork.knife"
        case .shop:
            if has("lego", "toy") { return "teddybear.fill" }
            if has("hugo boss", "kors", "clothes", "apparel", "fashion", "polo", "coach", "boutique") { return "tshirt.fill" }
            if has("pharmacy", "hudson", "cvs", "duane", "chemist") { return "cross.case.fill" }
            if has("book", "news") { return "book.fill" }
            if has("electronic", "tech", "inmotion", "headphone", "mobile_phone") { return "headphones" }
            if has("beauty", "cosmetics", "perfume", "sephora", "mac ") { return "sparkles" }
            if has("chocolate", "candy", "confectionery", "sweets") { return "gift.fill" }
            if has("jewel", "watch") { return "diamond.fill" }
            return "bag.fill"
        case .attraction:
            if has("movie", "cinema", "movietheater", "theater", "theatre", "amc") { return "film.fill" }
            if has("museum", "aquarium", "zoo", "planetarium") { return "building.columns.fill" }
            if has("golf", "bowling", "skating", "gokart") { return "figure.play" }
            if has("music", "concert", "live", "stage", "show") { return "music.mic" }
            return "star.fill"
        case .restroom: return "figure.dress.line.vertical.figure"
        case .transit: return hint == "bus_station" ? "bus.fill" : "tram.fill"
        case .lounge: return "sofa.fill"
        case .checkIn: return "ticket.fill"
        case .security: return "checkmark.shield.fill"
        case .baggage: return "suitcase.rolling.fill"
        case .parking: return "parkingsign"
        case .ground:
            switch hint {
            case "car_rental", "carrental": return "key.fill"
            case "pickup": return "figure.wave"
            default: return "car.fill"
            }
        case .gate: return "airplane"
        case .info: return "info"
        case .service, .other:
            if has("currency", "exchange", "bank", "atm") { return "dollarsign" }
            if has("spa", "xwell", "massage", "salon", "beauty") { return "leaf.fill" }
            if has("lounge") { return "sofa.fill" }
            if has("charging") { return "bolt.fill" }
            if has("elevator") { return "arrow.up.arrow.down" }
            if has("escalator", "stairs") { return "stairs" }
            if has("check-in", "ticket", "baggage") { return "suitcase.fill" }
            return "circle.fill"
        }
    }
}

/// Apple's place badge: a coloured disc with a white glyph, the name beside it in plain text with
/// a halo, wrapping to a few short lines rather than running across the neighbours.
struct IndoorPOIBadge: View {
    let poi: IndoorPOI

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: IndoorPOIStyle.symbol(for: poi))
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(IndoorPOIStyle.color(for: poi.category), in: Circle())
                .overlay(Circle().stroke(.white.opacity(0.9), lineWidth: 1.5))
                .shadow(color: .black.opacity(0.25), radius: 1, y: 0.5)
            WrappingLabelLayout(maxWidth: 110) {
                Text(poi.mapLabel)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
            }
            .shadow(color: Color(.systemBackground), radius: 1.5)
            .shadow(color: Color(.systemBackground), radius: 1.5)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(poi.name)
    }
}

/// Sizes text for a map annotation: its own width up to `maxWidth`, then as many lines as that
/// width needs. A map annotation measures its view with no size proposed, and `frame(maxWidth:)`
/// then reports the one-line height of the clamped text, so "Terminal 4 Pick-Up B" was cut to
/// "Terminal 4 Pick-…" on one line instead of wrapping.
struct WrappingLabelLayout: Layout {
    let maxWidth: CGFloat

    static func size(ideal: CGSize, wrapped: (CGFloat) -> CGSize, maxWidth: CGFloat) -> CGSize {
        let width = min(ideal.width, maxWidth)
        return CGSize(width: width, height: width < ideal.width ? wrapped(width).height : ideal.height)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let text = subviews.first else { return .zero }
        return Self.size(ideal: text.sizeThatFits(.unspecified),
                         wrapped: { text.sizeThatFits(ProposedViewSize(width: $0, height: nil)) },
                         maxWidth: maxWidth)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading,
                              proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}

/// The place picked in a venue directory, marked where the camera lands: its name on a plate over
/// a pin, above everything else, so a gate with no floor mapped is still found at a glance.
struct DirectoryPickMarker: View {
    let poi: IndoorPOI

    var body: some View {
        VStack(spacing: 3) {
            Text(poi.name)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Color.black.opacity(0.78), in: Capsule())
                .fixedSize()
            Image(systemName: IndoorPOIStyle.symbol(for: poi))
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(IndoorPOIStyle.color(for: poi.category), in: Circle())
                .overlay(Circle().stroke(.white, lineWidth: 2))
                .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Selected: \(poi.name)")
    }
}

/// Airport gate tag — the yellow "B20" label.
struct IndoorGateTag: View {
    let name: String
    /// A gate mapped without a floor shows on every floor, as an outlined tag rather than the
    /// solid one, so it doesn't claim to be on the floor you're looking at.
    var isFloorKnown = true

    var body: some View {
        Text(name)
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(isFloorKnown ? Color.black : IndoorPOIStyle.color(for: .gate))
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(isFloorKnown ? IndoorPOIStyle.color(for: .gate) : Color.black.opacity(0.55),
                        in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4)
                .strokeBorder(IndoorPOIStyle.color(for: .gate), style: StrokeStyle(lineWidth: 1, dash: isFloorKnown ? [] : [2, 2])))
            .fixedSize()
            .accessibilityLabel(name.hasPrefix("Gate") ? name : "Gate \(name)")
            .accessibilityValue(isFloorKnown ? "" : "Floor not mapped")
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
    /// From the venue's own places when they settle it (`IndoorViewModel.directoryCountsFromZero`).
    var countsFromZeroSettled: Bool? = nil
    let onSelect: (IndoorPOI) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    /// What a "Report a problem" send came to, shown in an alert.
    @State private var reportOutcome: String?
    /// "Report a Missing Place" asks which place first: a report naming nothing can't be acted on.
    @State private var isAskingForMissingPlace = false
    @State private var missingName = ""

    private var countsFromZero: Bool {
        countsFromZeroSettled ?? StatedFloor.countsFromZero(pois.filter { !$0.floorIsGuess }.map(\.floors))
    }

    private var grouped: [(IndoorPOI.Category, [IndoorPOI])] {
        let matching = pois.filter { $0.matches(query: query) }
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
                                    // A floor only guessed isn't stated: a wrong "Level 2" sends people upstairs.
                                    if let floor = floorLabel(for: poi) {
                                        Text(floor)
                                            .font(.subheadline)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            // Plain, or List tints the whole row like a link and swallows the tap.
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("indoorDirectoryRow")
                            .contextMenu {
                                Menu("Report a Problem") {
                                    ForEach(IndoorPlaceReport.Issue.aboutAPlace) { issue in
                                        Button(issue.rawValue) { send(issue, about: poi) }
                                    }
                                }
                            }
                        }
                    }
                }
                Section {
                    Button("Report a Missing Place") {
                        missingName = ""
                        isAskingForMissingPlace = true
                    }
                    .accessibilityIdentifier("indoorReportMissing")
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
            .alert("Report a Missing Place", isPresented: $isAskingForMissingPlace) {
                TextField("Name of the place", text: $missingName)
                Button("Send") { send(.missing, about: nil, missingName: missingName) }
                    .disabled(missingName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Which place is missing from \(IndoorBrowseButton.shortName(venueName))?")
            }
            .alert(reportOutcome ?? "", isPresented: Binding(get: { reportOutcome != nil }, set: { if !$0 { reportOutcome = nil } })) {
                Button("OK", role: .cancel) {}
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func floorLabel(for poi: IndoorPOI) -> String? {
        poi.floorIsGuess ? nil : StatedFloor.label(for: poi.floors, countsFromZero: countsFromZero)
    }

    /// Sent as map-data feedback (`IndoorPlaceReport`): the venue and the place as shown, never
    /// the person's location.
    private func send(_ issue: IndoorPlaceReport.Issue, about poi: IndoorPOI?, missingName: String? = nil) {
        let service = FeedbackService.shared
        let report = IndoorPlaceReport.report(issue: issue, venue: venueName, place: poi,
                                              floorLabel: poi.flatMap(floorLabel(for:)), missingName: missingName,
                                              diagnostics: service.diagnostics(includeLocation: false))
        Task {
            reportOutcome = switch await service.submit(report) {
            case .sent: "Thanks — the map will be checked."
            case .queued: "Thanks — it'll be sent when you're back online."
            case .rateLimited(let seconds): "Please wait \(seconds) s before sending another report."
            case .failed(let reason): reason
            }
        }
    }
}
