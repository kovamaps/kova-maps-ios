import MapboxMaps
import SwiftUI

/// Category colours and glyphs for indoor places, shared by the plan's layers
/// (`IndoorPlanLayers`), the directory and the directory's pick marker.
enum IndoorPOIStyle {
    /// The code on an airport's gate plate.
    static let gateText = UIColor(rgb: 0x3B310D)

    /// Round a badge, a dot and the selected place's marker at night.
    static let nightRing = UIColor(rgb: 0x343C4E)

    static func gatePlate(isDark: Bool) -> UIColor { UIColor(rgb: isDark ? 0xCFA416 : 0xFFC70D) }

    /// A badge's disc, top to bottom, sampled from Apple's.
    static func shades(for category: IndoorPOI.Category, isDark: Bool) -> (top: UIColor, bottom: UIColor) {
        let shades: (UInt32, UInt32)
        switch category {
        case .food, .lounge: shades = isDark ? (0xEA975A, 0xD66D35) : (0xFF9E40, 0xFC7A1C)
        case .shop: shades = isDark ? (0xE6CC75, 0xBE8E38) : (0xFBCF17, 0xF2A00E)
        case .restroom: shades = isDark ? (0x9F7CC6, 0x6F5199) : (0xBB7DF0, 0x8E4FCB)
        case .security: shades = isDark ? (0xEE898E, 0xC45362) : (0xF65A8E, 0xE1274E)
        case .gate: shades = isDark ? (0xCFA416, 0xCFA416) : (0xFFC70D, 0xFFC70D)
        case .info, .service, .other: shades = isDark ? (0xBAC4CF, 0x7E8894) : (0x9DA3AF, 0x7D818E)
        default:
            let base = UIColor(color(for: category))
            return (base.mixed(with: .white, 0.18), base.mixed(with: .black, isDark ? 0.15 : 0.05))
        }
        return (UIColor(rgb: shades.0), UIColor(rgb: shades.1))
    }

    /// White by day. At night a near-black of the disc's own hue, as Apple's are, but for the restrooms'
    /// figures, which stay white on their muted purple.
    static func glyphColor(for category: IndoorPOI.Category, isDark: Bool) -> UIColor {
        isDark && category != .restroom ? shades(for: category, isDark: true).bottom.mixed(with: .black, 0.75) : .white
    }

    /// Apple Maps' own colours: orange food and lounges, gold shops, purple restrooms, grey
    /// information and money, maroon checkpoints and mustard gates.
    static func color(for category: IndoorPOI.Category) -> Color {
        switch category {
        case .food, .lounge: Color(UIColor(rgb: 0xE2874D))
        case .shop: Color(UIColor(rgb: 0xD7A33C))
        case .attraction: Color(red: 0.69, green: 0.32, blue: 0.87)
        case .restroom: Color(UIColor(rgb: 0x9269BE))
        case .transit: Color(red: 0.20, green: 0.45, blue: 0.95)
        case .ground: Color(red: 0.10, green: 0.62, blue: 0.60)
        case .parking: Color(red: 0.24, green: 0.48, blue: 0.86)
        case .checkIn: Color(red: 0.30, green: 0.50, blue: 0.78)
        case .security: Color(UIColor(rgb: 0xD96E77))
        case .baggage: Color(red: 0.55, green: 0.45, blue: 0.35)
        case .gate: Color(UIColor(rgb: 0xCFA416))
        case .info, .service, .other: Color(UIColor(rgb: 0x80858F))
        }
    }

    /// A kind's own glyph, whatever place it's for.
    static func symbol(for category: IndoorPOI.Category) -> String {
        symbol(for: IndoorPOI(id: "", name: "", category: category, level: nil, coordinate: .init()))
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
            return "handbag.fill"
        case .attraction:
            if has("movie", "cinema", "movietheater", "theater", "theatre", "amc") { return "film.fill" }
            if has("museum", "aquarium", "zoo", "planetarium") { return "building.columns.fill" }
            if has("golf", "bowling", "skating", "gokart") { return "figure.play" }
            if has("music", "concert", "live", "stage", "show") { return "music.mic" }
            return "star.fill"
        case .restroom:
            switch hint {
            case "mens": return "figure.stand"
            case "womens": return "figure.stand.dress"
            default: return "figure.dress.line.vertical.figure"
            }
        case .transit: return hint == "bus_station" ? "bus.fill" : "tram.fill"
        case .lounge: return "sofa.fill"
        case .checkIn: return "ticket.fill"
        case .security: return "hand.raised.fill"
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
            switch hint {
            case "lodging": return "bed.double.fill"
            case "medical", "clinic", "doctors", "dentist": return "cross.fill"
            case "pets": return "pawprint.fill"
            case "atm", "bank": return "dollarsign"
            case "fitness_centre": return "figure.run"
            case "amusement_arcade", "miniature_golf", "bowling_alley": return "gamecontroller.fill"
            default: break
            }
            // A hall's room, told by its name alone. First: "Rejuvenation Space" isn't a spa.
            if poi.categoryIsGuess {
                if hint == "gallery" { return "photo.artframe" }
                if has("stair") { return "stairs" }
                if has("theater", "theatre", "auditorium", "stage") { return "theatermasks.fill" }
                if has("classroom", "lecture") { return "graduationcap.fill" }
                if has("laborator", "research") || name.split(whereSeparator: { !$0.isLetter }).contains("lab") { return "flask.fill" }
                if has("office") { return "briefcase.fill" }
                if has("study", "library") { return "book.fill" }
                return "door.left.hand.closed"
            }
            if has("currency", "exchange", "bank", "atm") { return "dollarsign" }
            if has("spa", "xwell", "massage", "salon", "beauty") { return "leaf.fill" }
            if has("lounge") { return "sofa.fill" }
            if has("charging") { return "bolt.fill" }
            if has("elevator") { return "arrow.up.arrow.down" }
            if has("escalator", "stairs") { return "stairs" }
            if has("check-in", "ticket", "baggage") { return "suitcase.fill" }
            return "mappin"
        }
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

/// The place picked inside an airport, as Apple marks it: its badge grown into a balloon over a dot on
/// the spot, its name below. The dot is the view's centre, which is where the map holds it.
struct AirportPlaceMarker: View {
    let poi: IndoorPOI
    let name: String
    let isDark: Bool

    private static let disc = 60.0, ring = 5.0, stem = 9.0, dot = 11.0
    private static var above: Double { disc + 2 * ring + stem + 2 }

    var body: some View {
        let (top, bottom) = IndoorPOIStyle.shades(for: poi.category, isDark: isDark)
        let ring = isDark ? Color(IndoorPOIStyle.nightRing) : .white
        VStack(spacing: 0) {
            Group {
                if poi.category == .gate {
                    Text(name).font(.system(size: 20, weight: .bold)).minimumScaleFactor(0.5).lineLimit(1).padding(6)
                } else {
                    Image(systemName: IndoorPOIStyle.symbol(for: poi)).font(.system(size: 26, weight: .semibold))
                }
            }
            .foregroundStyle(Color(poi.category == .gate ? IndoorPOIStyle.gateText : IndoorPOIStyle.glyphColor(for: poi.category, isDark: isDark)))
            .frame(width: Self.disc, height: Self.disc)
            .background(LinearGradient(colors: [Color(top), Color(bottom)], startPoint: .top, endPoint: .bottom), in: Circle())
            .padding(Self.ring)
            .background(ring, in: Circle())
            .overlay(alignment: .bottom) {
                Stem().fill(ring).frame(width: 22, height: Self.stem + 3).offset(y: Self.stem)
            }
            .frame(height: Self.above, alignment: .top)
            .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
            Circle()
                .fill(Color(bottom))
                .overlay(Circle().stroke(ring, lineWidth: 2))
                .frame(width: Self.dot, height: Self.dot)
            Text(name)
                .font(.system(size: 13, weight: .bold))
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .foregroundStyle(isDark ? Color.white : Color.black)
                .haloed(isDark ? .black : .white)
                .frame(width: 120, height: Self.above, alignment: .top)
                .padding(.top, 3)
                .padding(.bottom, -3)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Selected: \(name)")
        .accessibilityIdentifier("airportPlaceMarker")
    }

    private struct Stem: Shape {
        func path(in rect: CGRect) -> Path {
            Path { path in
                path.move(to: CGPoint(x: rect.minX, y: rect.minY))
                path.addQuadCurve(to: CGPoint(x: rect.midX, y: rect.maxY), control: CGPoint(x: rect.midX - 3, y: rect.minY + 3))
                path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY), control: CGPoint(x: rect.midX + 3, y: rect.minY + 3))
                path.closeSubpath()
            }
        }
    }
}

private extension View {
    /// The hard edge the map's own names have.
    func haloed(_ colour: Color) -> some View {
        let sides: [(Double, Double)] = [(1, 0), (-1, 0), (0, 1), (0, -1), (0.7, 0.7), (-0.7, 0.7), (0.7, -0.7), (-0.7, -0.7)]
        return sides.reduce(AnyView(self)) { AnyView($0.shadow(color: colour, radius: 0.3, x: $1.0, y: $1.1)) }
    }
}

/// Apple's floor control: one round button showing the current floor. Tapping it opens the
/// floors as a column in place — highest on top — and picking one closes it again.
struct IndoorFloorButton: View {
    let levels: [IndoorLevel]
    @Binding var selected: Double?
    /// Told when the list opens and closes, for the floor banner (`IndoorFloorBanner`).
    var onExpandedChange: (Bool) -> Void = { _ in }
    /// Set by a "Look Inside" tap: the list opens as soon as this button is on screen, and the
    /// request is cleared.
    var openRequested: Binding<Bool> = .constant(false)
    @State private var isExpanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func canShow(levels: [IndoorLevel], selected: Double?) -> Bool {
        guard let selected, levels.contains(where: { $0.value == selected }) else { return false }
        return levels.contains { $0.value != selected }
    }

    /// The current floor's own place in the list, highest at the top: lined up with the same place
    /// in the room there is, the whole of its row shows however little that is.
    static func listAnchor(levels: [IndoorLevel], selected: Double?) -> UnitPoint {
        guard let selected, levels.count > 1 else { return .bottom }
        return UnitPoint(x: 0.5, y: Double(levels.count { $0.value > selected }) / Double(levels.count - 1))
    }

    private func openIfRequested() {
        guard openRequested.wrappedValue, levels.count > 1 else { return }
        openRequested.wrappedValue = false
        isExpanded = true
    }

    private var currentLabel: String { selected.map { value in (levels.first { $0.value == value } ?? IndoorLevel(value: value)).label } ?? "–" }

    var body: some View {
        Group {
            if isExpanded {
                VStack(spacing: 6) {
                // Apple's X over the open list closes it without changing floor.
                Button {
                    Haptics.tap()
                    isExpanded = false
                } label: {
                    Image(systemName: "xmark")
                        .scaledFont(size: 14, weight: .semibold, relativeTo: .subheadline)
                        // As large as its disc holds.
                        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                        .foregroundStyle(.primary)
                        .frame(width: 36, height: 36)
                        .glassEffect(.regular.interactive(), in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                        .padding(-4)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close floors")
                .accessibilityIdentifier("indoorFloorClose")
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(levels.sorted { $0.value > $1.value }) { level in
                            let isSelected = level.value == selected
                            Button {
                                Haptics.select()
                                stepDirection = (selected ?? level.value) > level.value ? -1 : 1
                                selected = level.value
                                isExpanded = false
                            } label: {
                                Text(level.label)
                                    .scaledFont(size: 16, weight: .semibold, design: .rounded, relativeTo: .callout)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.4)
                                    .padding(.horizontal, 4)
                                    .foregroundStyle(Color.primary)
                                    .frame(width: 44, height: 44)
                                    // Apple's mark: a paler disc in the glass, not a coloured one.
                                    .background(isSelected ? Color.primary.opacity(0.20) : Color.clear, in: Circle())
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Floor \(level.label)")
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                            .accessibilityIdentifier("indoorLevel-\(level.label)")
                        }
                    }
                }
                // Up to six floors tall, less where the map has less room (the list then
                // scrolls), so it never runs up under the controls above it.
                .frame(width: 44)
                .frame(minHeight: 46, maxHeight: CGFloat(min(levels.count, 6)) * 46)
                // Opens on the current floor, and stays on it as the floor banner takes some room.
                .defaultScrollAnchor(Self.listAnchor(levels: levels, selected: selected))
                // Scrolling a tall venue's floors counts as using the list: it stays open.
                .onScrollPhaseChange { _, _ in listTouches &+= 1 }
                .padding(4)
                .glassEffect(.regular, in: Capsule())
                }
                .transition(.scale(scale: 0.6, anchor: .bottom).combined(with: .opacity))
            } else {
                Button {
                    Haptics.tap()
                    isExpanded = true
                } label: {
                    Text(currentLabel)
                        .scaledFont(size: 17, weight: .medium, design: .default, relativeTo: .body)
                        .lineLimit(1)
                        .minimumScaleFactor(0.4)
                        .padding(.horizontal, 5)
                        .foregroundStyle(.primary)
                        // The new floor's name rolls in, in step with the plan's cross-fade.
                        .contentTransition(.numericText(countsDown: stepDirection < 0))
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: Circle())
                // A swipe up or down on the button steps one floor without opening the list (high
                // priority: the button's tap mustn't fire as well when the swipe ends on it).
                .highPriorityGesture(DragGesture(minimumDistance: 14).onEnded { drag in
                    guard abs(drag.translation.height) > abs(drag.translation.width) else { return }
                    step(drag.translation.height < 0 ? 1 : -1)
                })
                .accessibilityLabel("Floor \(currentLabel)")
                .accessibilityHint("Shows the other floors. Swipe up or down for the next floor.")
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: step(1)
                    case .decrement: step(-1)
                    @unknown default: break
                    }
                }
                .accessibilityIdentifier("indoorFloorButton")
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: isExpanded)
        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: selected)
        // A different venue, or leaving one, shouldn't reopen on a stale list.
        .onChange(of: levels) { _, _ in
            isExpanded = false
            openIfRequested()
        }
        .onAppear { openIfRequested() }
        .onChange(of: openRequested.wrappedValue) { _, _ in openIfRequested() }
        .onChange(of: isExpanded) { _, open in onExpandedChange(open) }
        // Gone mid-list (zoomed out past the venue): the banner goes with it.
        .onDisappear { if isExpanded { onExpandedChange(false) } }
        // An open list nobody uses closes again, as Apple's does.
        .task(id: "\(isExpanded)-\(listTouches)") {
            guard isExpanded else { return }
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { isExpanded = false }
        }
    }

    /// -1 after stepping down, 1 after stepping up: which way the label rolls.
    @State private var stepDirection = 0
    /// Bumped whenever the open list is scrolled, restarting its close-when-unused timer.
    @State private var listTouches = 0

    /// The next floor up (1) or down (-1) from the selected one, if there is one.
    static func neighbour(of selected: Double?, in levels: [IndoorLevel], step: Int) -> Double? {
        let values = levels.map(\.value).sorted()
        guard let selected, let index = values.firstIndex(of: selected) else { return values.first }
        let next = index + step
        return values.indices.contains(next) ? values[next] : nil
    }

    private func step(_ direction: Int) {
        guard let next = Self.neighbour(of: selected, in: levels, step: direction) else { return }
        Haptics.select()
        stepDirection = direction
        selected = next
    }
}

/// Apple's banner while the floor list is open: the floor in words over the venue's name,
/// "Level 3 / John F. Kennedy International Airport (JFK)".
struct IndoorFloorBanner: View {
    let level: IndoorLevel?
    let venue: String
    /// What the floor is for, where the plan says: "Gates Level".
    var purpose: String? = nil

    static func title(for level: IndoorLevel?) -> String {
        guard let level else { return "Level" }
        return "Level \(level.label)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(purpose.map { "\(Self.title(for: level)) · \($0)" } ?? Self.title(for: level))
                .lineLimit(2)
                .scaledFont(size: 17, weight: .semibold, relativeTo: .body)
                .contentTransition(.numericText())
            Text(venue)
                .scaledFont(size: 13, relativeTo: .footnote)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("indoorFloorBanner")
    }
}

/// Apple's "Browse JFK": opens the venue's directory.
struct IndoorBrowseButton: View {
    let venueName: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            // In the gap between the control columns that the map screen gives it: the name a
            // little smaller or cut short, and beside a wide card, where hardly any of it would
            // show, no name at all.
            ViewThatFits(in: .horizontal) {
                Text("Browse \(Self.shortName(venueName))").frame(idealWidth: 100)
                Text("Browse")
            }
                .scaledFont(size: 15, weight: .semibold, relativeTo: .subheadline)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .foregroundStyle(.primary)
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Capsule())
        .accessibilityLabel("Browse \(Self.shortName(venueName))")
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

/// A directory row's icon, with the place's photo over it once one is found. Only businesses
/// (food, shops, lounges, attractions) look for a photo: a gate or a restroom has none worth a
/// lookup. `List` builds rows as they scroll in, so only rows on screen ever ask.
struct IndoorDirectoryThumbnail: View {
    let poi: IndoorPOI

    static let photoCategories: Set<IndoorPOI.Category> = [.food, .shop, .lounge, .attraction]

    static func photoURL(for poi: IndoorPOI) -> URL? {
        guard photoCategories.contains(poi.category) else { return nil }
        return PlacePhoto.url(matching: poi.name, at: poi.coordinate, maxWidthPx: 200, spanMetres: PlacePhoto.venueMatchSpan)
    }

    var body: some View {
        let icon = Image(systemName: IndoorPOIStyle.symbol(for: poi))
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 30, height: 30)
            .background(IndoorPOIStyle.color(for: poi.category), in: Circle())
        if let url = Self.photoURL(for: poi) {
            GooglePhotoImage(url: url) { image in
                image.resizable().scaledToFill()
                    .frame(width: 30, height: 30)
                    .clipShape(Circle())
            } placeholder: {
                icon
            }
            .frame(width: 30, height: 30)
        } else {
            icon
        }
    }
}

/// What the directory lists for a search, a kind and a terminal: apart from the view so it can be tested.
enum IndoorDirectoryListing {
    struct Group: Identifiable {
        let category: IndoorPOI.Category
        let places: [IndoorPOI]
        var id: IndoorPOI.Category { category }
    }

    /// The airport's terminals that have a row, in the order people count them ("Terminal 4"
    /// before "Terminal 10").
    static func terminals(in places: [IndoorPOI]) -> [String] {
        Set(places.compactMap(\.terminal)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// The kinds with a row in `terminal` (nil for all), in the directory's order.
    static func categories(in places: [IndoorPOI], terminal: String?) -> [IndoorPOI.Category] {
        let present = Set(places.lazy.filter { terminal.map($0.isListed) ?? true }.map(\.category))
        return IndoorPOI.Category.allCases.filter(present.contains)
    }

    /// Rows by kind. The terminal you're looking at comes first, then names as people count them:
    /// gate 9 before gate 10.
    static func groups(of places: [IndoorPOI], query: String = "", category: IndoorPOI.Category? = nil,
                       terminal: String? = nil, current: String? = nil) -> [Group] {
        let matching = places.filter {
            (category == nil || $0.category == category) && (terminal.map($0.isListed) ?? true) && $0.matches(query: query)
        }
        let byCategory = Dictionary(grouping: matching, by: \.category)
        return IndoorPOI.Category.allCases.compactMap { category in
            guard let rows = byCategory[category] else { return nil }
            return Group(category: category, places: rows.sorted { a, b in
                let aHere = current.map(a.isListed) ?? false, bHere = current.map(b.isListed) ?? false
                if aHere != bHere { return aHere }
                let order = a.name.localizedStandardCompare(b.name)
                if order != .orderedSame { return order == .orderedAscending }
                let place = (a.terminal ?? "").localizedStandardCompare(b.terminal ?? "")
                return place == .orderedSame ? a.id < b.id : place == .orderedAscending
            })
        }
    }

    /// The line under a row's name: its terminal, where the list covers several and the name
    /// doesn't say, then what a stop is on.
    static func subtitle(for place: IndoorPOI, showsTerminal: Bool) -> String? {
        let terminal = showsTerminal ? place.terminal.flatMap { place.name.localizedCaseInsensitiveContains($0) ? nil : $0 } : nil
        let parts = [terminal, place.detail].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// Apple's row of kinds over a venue's directory: one tap narrows the list, another clears it.
struct IndoorCategoryFilter: View {
    let categories: [IndoorPOI.Category]
    @Binding var selection: IndoorPOI.Category?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(categories, id: \.self) { category in
                    let isSelected = selection == category
                    Button {
                        Haptics.select()
                        selection = isSelected ? nil : category
                    } label: {
                        Label(category.title, systemImage: IndoorPOIStyle.symbol(for: category))
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(isSelected ? Color.white : Color.primary)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 44)
                            .background(isSelected ? Color.accentColor : Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
                            .contentShape(Capsule())
                    }
                    // Plain, or the list row takes the tap for all of them.
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityIdentifier("indoorCategory-\(category.rawValue)")
                }
            }
        }
        .scrollClipDisabled()
    }
}

/// The venue's directory: places grouped like Apple's (Food & Drink, Shops, …), searchable, each
/// with its floor. Picking one switches to that floor and flies the map there.
struct IndoorDirectoryView: View {
    let venueName: String
    let pois: [IndoorPOI]
    /// From the venue's own places when they settle it (`IndoorViewModel.directoryCountsFromZero`).
    var countsFromZeroSettled: Bool? = nil
    var arrivalNote: String? = nil
    var isLoading = false
    /// The terminal the map is over: its rows come first.
    var currentTerminal: String? = nil
    /// The airport plan the map draws, whose floors the rows go by (`MapboxIndoorViewModel.floorTitles`).
    var mapPlan: MapboxIndoorViewModel? = nil
    let onSelect: (IndoorPOI) -> Void
    @Environment(\.dismiss) private var dismiss
    /// The floors of `mapPlan`, by row: worked out as rows or labels arrive, not on every keystroke.
    @State private var mapFloors: [String: String] = [:]
    @State private var query = ""
    /// Picked in the row of kinds and the terminal menu; nil for all.
    @State private var category: IndoorPOI.Category?
    @State private var terminal: String?
    /// What a "Report a problem" send came to, shown in an alert.
    @State private var reportOutcome: String?
    /// "Report a Missing Place" asks which place first: a report naming nothing can't be acted on.
    @State private var isAskingForMissingPlace = false
    @State private var missingName = ""

    /// Resolve before filtering to gates or search results. A shop can be the
    /// only place on floor zero, and the venue's calibration takes precedence.
    static func countsFromZero(in directory: [IndoorPOI], settled: Bool?) -> Bool {
        settled ?? StatedFloor.countsFromZero(directory.filter { !$0.floorIsGuess }.map(\.floors))
    }

    /// The floor beside a row, and on the place's card (`AirportSpot`). None for one only guessed.
    static func floorLabel(for poi: IndoorPOI, countsFromZero: Bool) -> String? {
        poi.floorIsGuess ? nil : StatedFloor.label(for: poi.floors, countsFromZero: countsFromZero, names: poi.floorNames)
    }

    private var countsFromZero: Bool {
        Self.countsFromZero(in: pois, settled: countsFromZeroSettled)
    }

    /// Under this many rows the list is short enough to read without narrowing it.
    private static let filterThreshold = 12

    var body: some View {
        let terminals = IndoorDirectoryListing.terminals(in: pois)
        // A terminal or kind no longer in the list (the map's places are still arriving) doesn't
        // leave it empty.
        let terminal = terminal.flatMap { terminals.contains($0) ? $0 : nil }
        let categories = IndoorDirectoryListing.categories(in: pois, terminal: terminal)
        let category = category.flatMap { categories.contains($0) ? $0 : nil }
        let groups = IndoorDirectoryListing.groups(of: pois, query: query, category: category, terminal: terminal, current: currentTerminal)
        let showsTerminal = terminals.count > 1 && terminal == nil
        NavigationStack {
            List {
                if categories.count > 1, pois.count > Self.filterThreshold {
                    Section {
                        IndoorCategoryFilter(categories: categories, selection: $category)
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                }
                if let arrivalNote {
                    Section {
                        Text(arrivalNote)
                        if pois.isEmpty && isLoading {
                            ProgressView("Loading gates…")
                        } else {
                            Text(pois.isEmpty
                                 ? "No mapped gates available here yet. Close to explore the map or follow airport signs."
                                 : "Select a mapped gate to show it on the map. Follow airport signs for directions.")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if groups.isEmpty, !query.isEmpty {
                    ContentUnavailableView.search(text: query)
                        .listRowBackground(Color.clear)
                }
                ForEach(groups) { group in
                    Section(group.category.title) {
                        ForEach(group.places) { poi in
                            Button {
                                onSelect(poi)
                                dismiss()
                            } label: {
                                HStack(spacing: 12) {
                                    IndoorDirectoryThumbnail(poi: poi)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(poi.name).foregroundStyle(.primary)
                                        if let subtitle = IndoorDirectoryListing.subtitle(for: poi, showsTerminal: showsTerminal) {
                                            Text(subtitle)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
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
                if terminals.count > 1 {
                    ToolbarItem(placement: .topBarLeading) {
                        Menu {
                            Picker("Terminal", selection: $terminal) {
                                Text("All Terminals").tag(String?.none)
                                ForEach(terminals, id: \.self) { Text($0).tag(String?.some($0)) }
                            }
                        } label: {
                            Label(terminal ?? "All Terminals", systemImage: terminal == nil ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
                        }
                        .accessibilityLabel("Terminal: \(terminal ?? "All Terminals")")
                        .accessibilityIdentifier("indoorTerminalFilter")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onChange(of: MapFloorInputs(plan: mapPlan, pois: pois, countsFromZero: countsFromZero), initial: true) { _, _ in
            let countsFromZero = countsFromZero
            mapFloors = mapPlan?.floorTitles(for: pois) { Self.floorLabel(for: $0, countsFromZero: countsFromZero) } ?? [:]
        }
    }

    /// Everything `floorTitles` reads: the map's floors and buildings can arrive after its labels, and a
    /// row can gain its floor or terminal while the directory is open.
    private struct MapFloorInputs: Equatable {
        struct Row: Equatable {
            let id: String, name: String, latitude: Double, longitude: Double
            let floors: [Double], floorNames: [Double: String], floorIsGuess: Bool, terminal: String?
        }
        let labels: [MapboxIndoorLabel]
        let planRevision: Int
        let rows: [Row]
        let countsFromZero: Bool

        @MainActor
        init(plan: MapboxIndoorViewModel?, pois: [IndoorPOI], countsFromZero: Bool) {
            labels = plan?.labels ?? []
            planRevision = plan?.planRevision ?? 0
            // Nothing to work out with no plan of the map's.
            rows = plan == nil ? [] : pois.map {
                Row(id: $0.id, name: $0.name, latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude,
                    floors: $0.floors, floorNames: $0.floorNames, floorIsGuess: $0.floorIsGuess, terminal: $0.terminal)
            }
            self.countsFromZero = countsFromZero
        }
    }

    private func floorLabel(for poi: IndoorPOI) -> String? {
        if let title = mapFloors[poi.id] { return title.isEmpty ? nil : title }
        return Self.floorLabel(for: poi, countsFromZero: countsFromZero)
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
