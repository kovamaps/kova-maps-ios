import CoreLocation
import SwiftUI

// Renderer-independent home chrome: the floating glass search pill, the category chips under it,
// the right-hand map buttons, and the tab shell around the map. Nothing here touches Mapbox or
// MapKit, so the same file ports to the MapKit branch unchanged — MapScreen only decides when to
// show it and what the callbacks do.

/// A category the app can browse. `types` are Google Places (New) place types, each verified
/// against the live API rather than guessed — the pills *browse* by type the way Apple's do,
/// instead of pushing the word through autocomplete. `symbol` is what the results' map pins and
/// the home chips wear; `emoji` is what the in-search pill row shows.
struct SearchCategory: Hashable {
    let title: String
    let emoji: String
    let symbol: String
    let types: [String]

    static let all: [SearchCategory] = [
        .init(title: "Restaurants", emoji: "🍴", symbol: "fork.knife", types: ["restaurant"]),
        .init(title: "Groceries", emoji: "🛒", symbol: "cart.fill", types: ["supermarket"]),
        .init(title: "Coffee", emoji: "☕", symbol: "cup.and.saucer.fill", types: ["coffee_shop"]),
        .init(title: "Gas Stations", emoji: "⛽", symbol: "fuelpump.fill", types: ["gas_station"]),
        .init(title: "Parking", emoji: "🅿️", symbol: "parkingsign", types: ["parking"]),
        .init(title: "EV Charging", emoji: "⚡", symbol: "bolt.car.fill", types: ["electric_vehicle_charging_station"]),
        .init(title: "Fast Food", emoji: "🥪", symbol: "takeoutbag.and.cup.and.straw.fill", types: ["fast_food_restaurant"]),
        .init(title: "Shopping", emoji: "🛍️", symbol: "bag.fill", types: ["shopping_mall", "department_store"]),
        .init(title: "Movies", emoji: "🍿", symbol: "popcorn.fill", types: ["movie_theater"]),
    ]
}

/// Google Maps' front-screen search bar, in Liquid Glass: app mark, "Search here", mic, avatar.
/// The pill itself is only a launcher — tapping it opens the real search field in the sheet, so
/// all of the search logic stays in one place.
struct HomeSearchPill: View {
    let isRecording: Bool
    let onSearch: () -> Void
    let onVoice: () -> Void
    let onProfile: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onSearch) {
                HStack(spacing: 12) {
                    Image(systemName: "mappin.circle.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Color.accentColor)
                        .scaledFont(size: 26, relativeTo: .title2)
                        .accessibilityHidden(true)
                    Text("Search here")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.leading, 14)
                .frame(minHeight: 52)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Search here")
            .accessibilityIdentifier("homeSearchPill")

            Button(action: onVoice) {
                Image(systemName: isRecording ? "mic.fill" : "mic")
                    .scaledFont(size: 19, weight: .medium, relativeTo: .body)
                    .foregroundStyle(isRecording ? Color.red : Color.primary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Voice search")
            .accessibilityIdentifier("homeMicButton")

            Button(action: onProfile) {
                Image(systemName: "person.crop.circle.fill")
                    // A white figure on a solid accent disc: the old tinted-on-tinted glyph
                    // washed out against dark glass.
                    .symbolRenderingMode(.palette)
                    .scaledFont(size: 34, relativeTo: .title)
                    .foregroundStyle(.white, Color.accentColor)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Profile")
            .accessibilityIdentifier("profileButton")
            .padding(.trailing, 4)
        }
        .glassEffect(.regular.interactive(), in: Capsule())
    }
}

/// The horizontally scrolling chip row under the pill. One `GlassEffectContainer` so the chips
/// read as one piece of glass rather than seven separate ones.
struct HomeCategoryChips: View {
    let activeCategory: String?
    let onSelect: (SearchCategory) -> Void
    /// When set, a Departures chip leads the row and opens the nearby transit board. Only the
    /// search page passes it; the home screen's row stays categories only.
    var onDepartures: (() -> Void)? = nil
    /// When set, an Ask Kova chip follows Departures (the search page passes it, and only when
    /// Ask Kova can answer; home doesn't).
    var onAsk: (() -> Void)? = nil

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    if let onDepartures {
                        Button {
                            Haptics.tap()
                            onDepartures()
                        } label: {
                            Label("Departures", systemImage: "tram.fill")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Color.primary)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9)
                                .glassEffect(.regular.interactive(), in: Capsule())
                                .chipHitArea()
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Shows live subway and bus departures nearby")
                        .accessibilityIdentifier("departuresChip")
                    }
                    if let onAsk {
                        Button {
                            Haptics.tap()
                            onAsk()
                        } label: {
                            Label(AskKovaSheet.title, systemImage: "sparkles")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Color.primary)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9)
                                .glassEffect(.regular.interactive(), in: Capsule())
                                .chipHitArea()
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("askKova")
                    }
                    ForEach(SearchCategory.all, id: \.title) { category in
                        let isActive = activeCategory == category.title
                        Button {
                            Haptics.tap()
                            onSelect(category)
                        } label: {
                            Label(category.title, systemImage: category.symbol)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(isActive ? Color.white : Color.primary)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9)
                                .glassEffect(
                                    isActive ? .regular.tint(.accentColor).interactive() : .regular.interactive(),
                                    in: Capsule()
                                )
                                .chipHitArea()
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isActive ? .isSelected : [])
                        .accessibilityIdentifier("homeChip-\(category.title)")
                    }
                }
                .padding(.horizontal, 12)
                // With the chips' 44pt hit height, the row's height is what it was.
                .padding(.vertical, 1)
            }
        }
        .scrollClipDisabled()
        // Clip sideways to the safe area (a no-op on a regular iPhone, whose sides have none) so
        // the chips stop short of iPhone Duo's status-bar column instead of scrolling under the
        // clock; vertically the glass keeps its room to shadow.
        .mask {
            HStack(spacing: 0) {
                Rectangle()
                LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                    .frame(width: 28)
            }
            .padding(.vertical, -16)
        }
    }
}

/// A single round glass map button — layers, recenter.
struct HomeGlassCircleButton: View {
    let systemName: String
    var tint: Color = .primary
    let accessibilityLabel: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .scaledFont(size: 18, weight: .medium, relativeTo: .body)
                .foregroundStyle(tint)
                .frame(width: 52, height: 52)
                .contentShape(Circle())
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Circle())
        .accessibilityLabel(accessibilityLabel)
    }
}

/// Google's directions button: the one tinted, rounded-square button in the stack.
struct HomeDirectionsButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.triangle.turn.up.right.diamond.fill")
                .scaledFont(size: 22, weight: .semibold, relativeTo: .title3)
                .foregroundStyle(.white)
                .frame(width: 58, height: 58)
                .contentShape(RoundedRectangle(cornerRadius: 18))
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.tint(.accentColor).interactive(), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .accessibilityLabel("Directions")
        .accessibilityIdentifier("homeDirectionsButton")
    }
}

// MARK: - Tabs

enum HomeTab: Hashable {
    case explore, discover, you
}

/// The app's root: a native iOS 26 TabView, whose tab bar is Liquid Glass out of the box. The map
/// tab draws edge to edge underneath it.
struct HomeTabView: View {
    @State private var tab: HomeTab = {
        #if DEBUG
        // `-WaypointDebugTab you` opens on the You tab, for screenshots.
        switch UserDefaults.standard.string(forKey: "WaypointDebugTab") {
        case "you": return .you
        case "discover": return .discover
        default: break
        }
        #endif
        return .explore
    }()
    @State private var searchViewModel = SearchViewModel()
    #if DEBUG
    /// `-WaypointDebugTransitSheet subway|bus` (see `DebugTransitSheet`).
    @State private var debugTransit = DebugTransitSheet.launch
    @State private var showsDebugTransit = DebugTransitSheet.launch != nil

    private func debugShowGuide() {
        // `-WaypointDebugShowGuide YES` lays the first guide on the map, for screenshots.
        guard UserDefaults.standard.bool(forKey: "WaypointDebugShowGuide") else { return }
        Task {
            try? await Task.sleep(for: .seconds(8))
            guard let guide = searchViewModel.guides.guides.first else { return }
            searchViewModel.showGuide(ActiveGuide(
                id: "guide-\(guide.id)", title: guide.title, subtitle: guide.subtitle, symbol: guide.symbol,
                footer: "", places: guide.places,
                photoURL: { searchViewModel.guides.photoURL(for: $0, maxWidthPx: $1) }))
        }
    }
    #endif

    /// To the map first, the choice a turn later. Made together, the place's card came up in a tab
    /// still arriving: its load was called off as SwiftUI swapped the tabs, and the card stayed
    /// empty.
    private func showOnMap(_ choose: @escaping () -> Void) {
        tab = .explore
        Task { @MainActor in choose() }
    }

    var body: some View {
        TabView(selection: $tab) {
            Tab("Explore", systemImage: "mappin.and.ellipse", value: HomeTab.explore) {
                MapScreen(searchViewModel: searchViewModel)
                    #if DEBUG
                    .onAppear { debugShowGuide() }
                    #endif
            }
            // Full-width pages, like the search page: on iPhone Duo's closed screen the
            // vertical status rail was sitting on top of the guide cards and the avatar.
            Tab("Discover", systemImage: "sparkles", value: HomeTab.discover) {
                DiscoverTabView(searchViewModel: searchViewModel) { showOnMap($0) }
                    .horizontalStatusBarOnDuo(true)
            }
            Tab("You", systemImage: "bookmark", value: HomeTab.you) {
                YouTabView(searchViewModel: searchViewModel) { showOnMap($0) }
                    .horizontalStatusBarOnDuo(true)
            }
        }
        #if DEBUG
        .sheet(isPresented: $showsDebugTransit) {
            if let debugTransit {
                TransitItinerarySheet(route: debugTransit.route, destinationName: debugTransit.destinationName,
                                      onClose: { showsDebugTransit = false })
            }
        }
        #endif
    }
}

/// "You": saved places and recents — the content the old home card carried, moved off the map
/// the way Google moves it. Picking one hops back to Explore with the place selected.
struct YouTabView: View {
    let searchViewModel: SearchViewModel
    /// Goes to the map, then makes the choice given (`HomeTabView.showOnMap`).
    let onShowOnMap: (@escaping () -> Void) -> Void
    @State private var isShowingProfile = false
    @State private var editingFavorite: FavoritePlace?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    CollectionsButton { place in
                        onShowOnMap { searchViewModel.selectFavorite(place) }
                    }
                }
                Section("Saved") {
                    if searchViewModel.favoritesStore.favorites.isEmpty {
                        ContentUnavailableView(
                            "No saved places yet",
                            systemImage: "star",
                            description: Text("Tap the star on any place to save it here.")
                        )
                    }
                    ForEach(searchViewModel.favoritesStore.favorites) { favorite in
                        Button {
                            onShowOnMap { searchViewModel.selectFavorite(favorite) }
                        } label: {
                            row(title: favorite.displayTitle, subtitle: favorite.subtitle, symbol: favorite.defaultSymbol, tint: favorite.tint, emoji: favorite.emoji)
                        }
                        .accessibilityIdentifier("savedPlaceRow")
                        .swipeActions {
                            Button("Remove", systemImage: "trash", role: .destructive) {
                                searchViewModel.favoritesStore.remove(favorite)
                            }
                            Button("Edit", systemImage: "pencil") { editingFavorite = favorite }
                                .tint(.blue)
                        }
                    }
                }
                if !searchViewModel.recentsStore.recents.isEmpty {
                    Section("Recents") {
                        ForEach(searchViewModel.recentsStore.recents) { recent in
                            Button {
                                onShowOnMap { searchViewModel.selectRecent(recent) }
                            } label: {
                                row(title: recent.title, subtitle: recent.subtitle, symbol: "clock", tint: .secondary)
                            }
                            .swipeActions {
                                Button("Remove", systemImage: "trash", role: .destructive) {
                                    searchViewModel.recentsStore.remove(recent)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("You")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Profile", systemImage: "person.crop.circle") { isShowingProfile = true }
                }
            }
            .sheet(item: $editingFavorite) { favorite in
                EditFavoriteSheet(favorite: favorite) { title, emoji, colorHex, role in
                    searchViewModel.favoritesStore.update(favorite, title: title, emoji: emoji, colorHex: colorHex, role: role)
                }
            }
            .sheet(isPresented: $isShowingProfile) {
                ProfileSheet(coordinator: searchViewModel.syncCoordinator, favorites: searchViewModel.favoritesStore, recents: searchViewModel.recentsStore)
            }
        }
        // On the stack, so pages pushed inside it keep the column too.
        .readableListWidth()
    }

    private func row(title: String, subtitle: String, symbol: String, tint: Color, emoji: String? = nil) -> some View {
        HStack(spacing: 12) {
            Group {
                if let emoji, !emoji.isEmpty {
                    Text(emoji)
                } else {
                    Image(systemName: symbol).foregroundStyle(tint)
                }
            }
            .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(.primary)
                if !subtitle.isEmpty {
                    Text(subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
        .contentShape(Rectangle())
    }
}

/// "Discover": the trending, suggested, guide and city-guide shelves that used to sit behind the
/// search field, given a tab of their own. Same view models and sections as search, so both stay
/// in sync; picking a place hops back to Explore with it selected.
struct DiscoverTabView: View {
    let searchViewModel: SearchViewModel
    /// Goes to the map, then makes the choice given (`HomeTabView.showOnMap`).
    let onShowOnMap: (@escaping () -> Void) -> Void
    @State private var openGuide: ActiveGuide?

    private var guides: [ActiveGuide] {
        searchViewModel.guides.guides.map { guide in
            ActiveGuide(
                id: "guide-\(guide.id)", title: guide.title, subtitle: guide.subtitle, symbol: guide.symbol,
                footer: "Assembled from the highest-rated nearby places on Google, not an editorial guide.",
                places: guide.places,
                photoURL: { searchViewModel.guides.photoURL(for: $0, maxWidthPx: $1) })
        }
    }

    private var cityGuides: [ActiveGuide] {
        searchViewModel.cityGuides.cityGuides.map { city in
            ActiveGuide(
                id: "city-\(city.id)", title: city.name, subtitle: "\(city.places.count) top-rated places",
                symbol: "building.2.fill",
                footer: "Top-rated attractions in \(city.name) on Google, not an editorial guide.",
                places: city.places,
                photoURL: { searchViewModel.cityGuides.photoURL(for: $0, maxWidthPx: $1) })
        }
    }

    /// The last fix Core Location already has — enough for "0.4 mi" labels without this tab
    /// running a location manager of its own next to the map's.
    private var currentLocation: CLLocation? { LastKnownLocation.current }

    private var isEmpty: Bool {
        searchViewModel.discover.suggestedPlaces.isEmpty
            && searchViewModel.discover.trendingRestaurants.isEmpty
            && searchViewModel.guides.guides.isEmpty
            && searchViewModel.cityGuides.cityGuides.isEmpty
    }

    var body: some View {
        NavigationStack {
            List {
                if let center = searchViewModel.lastRegionCenter ?? currentLocation?.coordinate,
                   CitiBikeSection.covers(center) {
                    CitiBikeSection(center: center) { item in
                        onShowOnMap { searchViewModel.selectBikeStation(item) }
                    }
                }
                if isEmpty {
                    if searchViewModel.discover.isLoading || searchViewModel.cityGuides.isLoading {
                        HStack { Spacer(); ProgressView(); Spacer() }
                            .listRowBackground(Color.clear)
                    } else {
                        ContentUnavailableView(
                            "Nothing to discover yet",
                            systemImage: "sparkles",
                            description: Text("Kova Maps needs your location to find places nearby. Pull down to try again.")
                        )
                        .listRowBackground(Color.clear)
                    }
                }
                GuideShelf(title: "Guides", guides: guides) { openGuide = $0 }
                GuideShelf(title: "City Guides", guides: cityGuides) { openGuide = $0 }
                DiscoverSections(discover: searchViewModel.discover, currentLocation: currentLocation) { place in
                    show(place)
                }
                if !isEmpty {
                    Section {
                        GoogleMapsAttribution()
                            .listRowSeparator(.hidden)
                    }
                }
            }
            .listStyle(.plain)
            .navigationTitle("Discover")
            .refreshable { searchViewModel.loadDiscover(fallback: currentLocation?.coordinate) }
            .onAppear {
                searchViewModel.loadDiscover(fallback: currentLocation?.coordinate)
                #if DEBUG
                // `-WaypointDebugOpenGuide YES` opens the first guide once they've loaded.
                if UserDefaults.standard.bool(forKey: "WaypointDebugOpenGuide") {
                    Task {
                        try? await Task.sleep(for: .seconds(6))
                        openGuide = guides.first
                    }
                }
                #endif
            }
            .fullScreenCover(item: $openGuide) { guide in
                GuideDetailScreen(
                    guide: guide,
                    currentLocation: currentLocation,
                    onShowOnMap: {
                        openGuide = nil
                        onShowOnMap { searchViewModel.showGuide(guide) }
                    },
                    onSelectPlace: { place in
                        openGuide = nil
                        // Together: a guide alone for a moment framed itself first.
                        onShowOnMap {
                            searchViewModel.showGuide(guide, focusing: place)
                            searchViewModel.selectDiscover(place)
                        }
                    },
                    onClose: { openGuide = nil }
                )
            }
        }
        // On the stack, so pages pushed inside it keep the column too.
        .readableListWidth()
    }

    private func show(_ place: DetailedPlace) {
        onShowOnMap { searchViewModel.selectDiscover(place) }
    }
}

private extension View {
    /// A finger's 44pt to tap, around a capsule drawn the height its text needs.
    func chipHitArea() -> some View {
        frame(minHeight: 44).contentShape(Rectangle())
    }
}
