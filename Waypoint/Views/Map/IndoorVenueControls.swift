import MapboxMaps
import SwiftUI

/// Category colours and glyphs for indoor places, shared by the plan's layers
/// (`IndoorPlanLayers`), the directory and the directory's pick marker.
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

    private func openIfRequested() {
        guard openRequested.wrappedValue, levels.count > 1 else { return }
        openRequested.wrappedValue = false
        isExpanded = true
    }

    private var currentLabel: String { selected.map { IndoorLevel(value: $0).label } ?? "–" }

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
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 36, height: 36)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: Circle())
                .accessibilityLabel("Close floors")
                .accessibilityIdentifier("indoorFloorClose")
                ScrollView {
                VStack(spacing: 2) {
                    ForEach(levels.reversed()) { level in
                        let isSelected = level.value == selected
                        Button {
                            Haptics.select()
                            stepDirection = (selected ?? level.value) > level.value ? -1 : 1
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
                // Up to six floors tall, less where the map has less room (the list then
                // scrolls), so it never runs up under the controls above it.
                .frame(width: 52)
                .frame(minHeight: 46, maxHeight: CGFloat(min(levels.count, 6)) * 46)
                .defaultScrollAnchor(.bottom)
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
                        .font(.system(size: 17, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary)
                        // The new floor's name rolls in, in step with the plan's cross-fade.
                        .contentTransition(.numericText(countsDown: stepDirection < 0))
                        .frame(width: 48, height: 48)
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
    let level: Double?
    let venue: String

    static func title(for level: Double?) -> String {
        guard let level else { return "Level" }
        return "Level \(IndoorLevel(value: level).label)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(Self.title(for: level))
                .font(.system(size: 17, weight: .semibold))
                .contentTransition(.numericText())
            Text(venue)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .lineLimit(1)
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
            Text("Browse \(Self.shortName(venueName))")
                .font(.system(size: 15, weight: .semibold))
                // Centred over the map, outside the control columns' layout: one line, and
                // `shortName` keeps it under 24 characters, so it never reaches them.
                .lineLimit(1)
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

/// The venue's directory: places grouped like Apple's (Food & Drink, Shops, …), searchable, each
/// with its floor. Picking one switches to that floor and flies the map there.
struct IndoorDirectoryView: View {
    let venueName: String
    let pois: [IndoorPOI]
    /// From the venue's own places when they settle it (`IndoorViewModel.directoryCountsFromZero`).
    var countsFromZeroSettled: Bool? = nil
    var arrivalNote: String? = nil
    var isLoading = false
    let onSelect: (IndoorPOI) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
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

    private var countsFromZero: Bool {
        Self.countsFromZero(in: pois, settled: countsFromZeroSettled)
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
                ForEach(grouped, id: \.0) { category, items in
                    Section(category.title) {
                        ForEach(items) { poi in
                            Button {
                                onSelect(poi)
                                dismiss()
                            } label: {
                                HStack(spacing: 12) {
                                    IndoorDirectoryThumbnail(poi: poi)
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
